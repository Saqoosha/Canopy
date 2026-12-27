import Cocoa
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "ShimProcess")

@MainActor
protocol ShimProcessDelegate: AnyObject {
    func shimProcessDidDisconnect(_ shim: ShimProcess, sessionId: String)
    func shimProcessDidCrash(_ shim: ShimProcess, status: Int32)
    /// The CLI reported a session id — it is alive and (on a reconnect) the
    /// resume succeeded. Lets the reconnect state machine reset its retry
    /// budget only on a confirmed-live session, never on a mere shim spawn.
    func shimProcessDidBecomeReady(_ shim: ShimProcess)
}

/// Manages a Node.js subprocess running the vscode-shim that bridges the CC extension
/// to Canopy's WKWebView via stdin/stdout NDJSON.
///
/// Thread safety: `stdoutLines` is only accessed from the stdout readabilityHandler
/// (serialized by the system). All other mutable state (`isReady`, `pendingMessages`, etc.)
/// is only accessed from the main thread. Stdin writes are serialized via `writeQueue`.
final class ShimProcess: NSObject, WKScriptMessageHandler, @unchecked Sendable {

    /// Every env key Canopy assigns to a shim itself.
    ///
    /// A shim's environment starts from `ProcessInfo.processInfo.environment`, and
    /// each of these is assigned CONDITIONALLY — so on the branch that does not
    /// assign it, whatever the launching shell exported survives into the child.
    /// That is always wrong: these encode a decision Canopy just made, and Canopy
    /// is developed by launching it from a shell.
    ///
    /// What an inherited value costs, per key, because the answers differ:
    /// `CANOPY_SSH_HOST` alone gates `vscode-shim/index.js`'s fs/spawn patches, so
    /// it puts a LOCAL session into SSH mode and keys its `workspaceState` file as
    /// remote. `CANOPY_SSH_WRAPPER_PATH` is read by `workspace.js`'s
    /// `createConfiguration` with no SSH gate at all, so it hands every local
    /// session a `claudeProcessWrapper` that then exits 1 at
    /// `ssh-claude-wrapper.sh`'s own `CANOPY_SSH_HOST` guard. `CANOPY_SSH_CWD` is
    /// read only past that guard and is inert on its own — listed anyway, so the
    /// rule is "everything Canopy assigns" rather than a judgement call per key.
    /// `CANOPY_REMOTE_RESUME` resumes a conversation the user did not pick.
    /// `CANOPY_REMOTE_MODEL` / `CANOPY_REMOTE_EFFORT` pick a model they did not.
    /// `CANOPY_PANE` misattributes notifications — and a Canopy launched from a
    /// terminal inside another Canopy session inherits a real one.
    ///
    /// Deliberately NOT a `CANOPY_*` prefix sweep. The shim also reads dev
    /// overrides Canopy never assigns — `CANOPY_CJK_DEBUG`,
    /// `CANOPY_DISABLE_CJK_EMPHASIS_REPAIR` — which are exported on purpose, and a
    /// prefix rule would eat exactly those. The membership test is "Canopy writes
    /// this key", so adding a new one here is part of adding the assignment.
    ///
    /// `CLAUDE_CODE_SESSION_NAME` is scrubbed on its own branch below instead: it
    /// is not Canopy's namespace, and its reasoning is specific to peer names.
    /// `ANTHROPIC_BASE_URL` and friends are deliberately absent — an inherited
    /// custom endpoint is a supported way to launch Canopy, and
    /// `sessionUsesCustomEndpoint` reads the environment for exactly that reason.
    static let canopyAssignedEnvKeys = [
        "CANOPY_SSH_HOST",
        "CANOPY_SSH_CWD",
        "CANOPY_SSH_WRAPPER_PATH",
        "CANOPY_REMOTE_RESUME",
        "CANOPY_REMOTE_MODEL",
        "CANOPY_REMOTE_EFFORT",
        "CANOPY_PANE",
        "CANOPY_OPEN_KEY",
        "CANOPY_CLI_CWD",
        "CANOPY_WORKTREE",
        "CANOPY_CONTROL_SOCK",
        assignedModelMarkerKey,
        // Not Canopy's namespace, but Canopy assigns it per session: an
        // inherited one would put every session into coordinator mode.
        coordinatorModeEnvKey,
        coordinatorExtraToolsEnvKey,
    ]

    /// The CLI's own switch for coordinator mode: the session gets only the
    /// worker tools (Agent, SendMessage, TaskStop) and delegates everything.
    static let coordinatorModeEnvKey = "CLAUDE_CODE_COORDINATOR_MODE"
    /// Comma-separated tools added to a coordinator's set.
    static let coordinatorExtraToolsEnvKey = "CLAUDE_CODE_COORDINATOR_EXTRA_TOOLS"

    /// New local sessions only. A resume gets the mode its transcript recorded
    /// from the CLI, and a transcript with none would otherwise be switched.
    nonisolated static func setsCoordinatorEnv(local: Bool, coordinator: Bool, resumesTranscript: Bool) -> Bool {
        local && coordinator && !resumesTranscript
    }

    /// Drops `canopyAssignedEnvKeys` from an inherited environment. Both shim
    /// spawners call this — `ShimProcess` and `RemoteSessionsBridge` — because a
    /// per-site `removeValue` is a list that only one of them ever has all of.
    static func scrubbingCanopyAssignedKeys(_ environment: [String: String]) -> [String: String] {
        var scrubbed = environment
        if let mine = scrubbed[assignedModelMarkerKey], scrubbed["ANTHROPIC_MODEL"] == mine {
            scrubbed.removeValue(forKey: "ANTHROPIC_MODEL")
        }
        for key in canopyAssignedEnvKeys { scrubbed.removeValue(forKey: key) }
        return scrubbed
    }
    weak var webView: WKWebView?

    // MARK: - Mirror webviews (multi-client spike)

    /// A client of this shim besides the primary `webView`. Each webview drops an
    /// `io_message` on any channel but its own, so channel ids are translated both ways.
    private struct MirrorClient {
        weak var sink: (any MirrorSink)?
        /// The channel this client minted in its own `launch_claude`.
        var channelId: String?
    }
    private var mirrors: [ObjectIdentifier: MirrorClient] = [:]

    /// Clients attached besides the primary webview. The daemon has no
    /// primary, so for it this is every client.
    var mirrorCount: Int { mirrors.count }

    /// When this session last became quiet: shim creation, the last mirror
    /// detaching, or the last turn ending, whichever is latest. Read by `DaemonReaper`.
    private(set) var quietSince = Date()

    /// The phone holds its sessions until Stop; a control-opened one is held only
    /// while a `listen` covers it, so a client that went away does not leave it running.
    /// A job that `JobWatcher.holdsSession` keeps holds its session too.
    nonisolated static func reaperHolds(heldByPhone: Bool, openedByControl: Bool, watched: Bool,
                                        activeJob: Bool) -> Bool {
        heldByPhone || (openedByControl && watched) || activeJob
    }

    var reaperInputs: SessionReaper.Inputs {
        SessionReaper.Inputs(
            attachedClients: mirrors.count + (webView == nil ? 0 : 1),
            isBusy: SessionReaper.isBusy(working: busyForHolds, permissionPending: !pendingPermissionRequestIds.isEmpty,
                                         asking: lastAssistantHadAskUserQuestion,
                                         backgroundTasks: pendingBackgroundTaskIds.count),
            quietSince: quietSince,
            heldOpen: Self.reaperHolds(heldByPhone: boundSession?.heldOpenByPhone ?? false,
                                       openedByControl: boundSession?.openedByControl ?? false,
                                       watched: boundSession.map {
                                           ControlEventLog.shared.watch.isWatched($0.id.uuidString, now: Date())
                                       } ?? false,
                                       activeJob: JobWatcher.holdsSession(boundSession?.jobs ?? [])))
    }

    /// A remote client holds an upgrade only when it will not re-attach by itself;
    /// a local pane always re-attaches (`MirrorPaneView`'s `isDaemon` branch).
    nonisolated static func remoteClientBlocksUpgrade(isLocal: Bool, reattaches: Bool) -> Bool {
        !isLocal && !reattaches
    }

    /// Why restarting the daemon now would lose something of this session's, or nil.
    /// Wider than the reaper's busy: a restart also drops what is in flight between
    /// turns, and a remote client that will not re-attach on its own. Checked only
    /// while an upgrade waits, since the transcript lookup can scan the store.
    var upgradeBlocker: String? {
        if let reason = restartLosesWork { return reason }
        if boundSession?.pendingInitialPrompt != nil { return "the first prompt has not been sent" }
        if mirrors.values.contains(where: { client in
            client.sink.map { Self.remoteClientBlocksUpgrade(isLocal: $0.isLocalClient, reattaches: $0.reattachesAfterRestart) } ?? false
        }) {
            return "a phone or another Mac without automatic reconnect is attached"
        }
        // Only while a pane shows it (one nobody watches the reaper would stop anyway). Local
        // only: a remote session's transcript is on the other machine, and the lookup would
        // scan the store.
        if !mirrors.isEmpty, case .local = boundSession?.origin, let id = boundSession?.resumeId {
            return Self.resumeAfterRestartBlocker(
                jsonlPath: Self.jsonlPath(sessionId: id, workingDirectory: workingDirectory),
                workingDirectory: workingDirectory)
        }
        return nil
    }

    /// Why the restarted daemon would refuse to resume this session (`MirrorServer.startRequestedSession`), or nil.
    /// The folder case is a worktree removed after its PR merged while the pane stayed open: the
    /// running CLI does not notice, and the restart is what ends it for good.
    static func resumeAfterRestartBlocker(
        jsonlPath: String?,
        workingDirectory: URL,
        folderExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> String? {
        guard let jsonlPath else { return "a watched session has no transcript yet" }
        let folder = effectiveVCSDirectory(jsonlPath: jsonlPath, workingDirectory: workingDirectory)
        guard folderExists(folder) else {
            return "its folder \(folder.lastPathComponent) was removed, so it could not resume after a restart"
        }
        return nil
    }

    /// Names this session in `~/.canopy/viewers`, where `canopy-remote-open.sh`
    /// looks up where to open things. Per process, so a file left behind by a
    /// crash can never be read as another session's.
    let openRedirectKey = UUID().uuidString

    private enum RequestOwner {
        case primary
        case mirror(ObjectIdentifier)
    }
    /// Outstanding webview→extension request ids and who sent them, so the
    /// `response` goes only to that webview. An id nobody recorded — a
    /// request Canopy itself made — falls through to the broadcast.
    private var requestOwners: [String: RequestOwner] = [:]

    /// In-flight `authenticate_mcp_server` requests from another Mac, by id.
    /// The extension opens the OAuth page (`open_url` from the shim) before it
    /// answers, so while one is outstanding that page belongs on the Mac that
    /// asked, not on this screen (the daemon host nobody is sitting at).
    private var remoteMcpAuthRequests: [String: ObjectIdentifier] = [:]

    /// The other Mac an `open_url` from the shim should go to, if any.
    private var mcpAuthURLTarget: (any MirrorSink)? {
        remoteMcpAuthRequests.values.lazy.compactMap { self.mirrors[$0]?.sink }
            .first { Self.takesRemoteMcpAuth($0) }
    }

    /// A Mac on another machine that takes `open_url` frames. The phone is left
    /// out: it has its own browser story, and the local GUI is this machine.
    private static func takesRemoteMcpAuth(_ sink: any MirrorSink) -> Bool {
        sink.acceptsFileTransfers && !sink.isLocalClient
    }

    /// Rewrites an `authenticate_mcp_server` response for a client on another
    /// machine. The CLI waits for the OAuth redirect on THIS machine's
    /// localhost, so the browser on the client lands on a connection error;
    /// `isWebUI` makes the extension's own panel offer a field to paste that
    /// address-bar URL, which goes back as `submit_mcp_oauth_callback_url`.
    /// `requiresUserAction` is forced because the panel is shown only then.
    static func patchingMcpAuthForRemoteClient(_ payload: [String: Any]) -> [String: Any] {
        guard var message = payload["message"] as? [String: Any],
              var response = message["response"] as? [String: Any],
              response["type"] as? String == "authenticate_mcp_server",
              let authURL = response["authUrl"] as? String,
              Self.redirectsToLocalhost(authURL)
        else { return payload }
        response["isWebUI"] = true
        response["requiresUserAction"] = true
        message["response"] = response
        var out = payload
        out["message"] = message
        return out
    }

    /// Whether an OAuth URL's `redirect_uri` is a loopback callback. A claude.ai
    /// proxy server's URL has none; its flow finishes in the browser.
    static func redirectsToLocalhost(_ authURL: String) -> Bool {
        guard let redirect = URLComponents(string: authURL)?.queryItems?
                .first(where: { $0.name == "redirect_uri" })?.value,
              let host = URLComponents(string: redirect)?.host?.lowercased()
        else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]" || host == "::1"
    }

    /// `tool_permission_request` and `user_dialog_request` frames still awaiting an answer, re-sent to a client that launches late.
    private var outstandingDialogRequests: [String: [String: Any]] = [:]

    /// The latest frame of each `launchStateRequestKinds` kind, re-sent to a client that launches late.
    private var launchStateRequests: [String: [String: Any]] = [:]

    /// Extension→webview requests sent once around launch, with no way for a webview to ask again.
    /// `engine_surface_state` (2.1.299) says whether a channel serves mods drawing; a webview that
    /// never gets it hides every transcript row until a 20 s timeout ("Waiting for your plugins…").
    /// The webview answers neither, so a re-send leaves no response to route.
    nonisolated static let launchStateRequestKinds: Set<String> = ["engine_surface_state", "engine_hooks_kept"]

    /// The `launchStateRequestKinds` kind of a `from-extension` frame's inner message, or nil.
    nonisolated static func launchStateKind(_ inner: [String: Any]) -> String? {
        guard inner["type"] as? String == "request",
              let kind = (inner["request"] as? [String: Any])?["type"] as? String,
              launchStateRequestKinds.contains(kind)
        else { return nil }
        return kind
    }

    /// The kept launch-state frames for a webview joining `live` on its own channel `own`.
    /// A frame scoped to a channel other than `live` belongs to an earlier launch and is left out.
    nonisolated static func launchStateReplay(_ kept: [String: [String: Any]], live: String, to own: String) -> [[String: Any]] {
        kept.sorted { $0.key < $1.key }.compactMap { _, frame in
            let channel = (frame["message"] as? [String: Any])?["channelId"] as? String ?? ""
            if channel.isEmpty { return frame }
            return channel == live ? retargeted(frame, from: live, to: own) : nil
        }
    }

    /// The primary webview's own minted channel. Equal to `channelId` while
    /// the primary owns the live channel; differs once a mirror's launch was
    /// the one forwarded, in which case the primary is translated like a
    /// mirror. Nil before the primary's first `launch_claude`.
    private var primaryOwnChannel: String?
    /// Whether the extension currently holds the channel in `channelId`.
    private var liveChannelOpen = false {
        didSet { if !liveChannelOpen { awaitedStart = nil } }
    }
    /// The first webview's `init_response`, kept so a later webview's `init` can be
    /// answered here. Forwarding it is fatal: the extension's `init` handler
    /// reads a second init as "the client reloaded" and closes EVERY channel
    /// (measured — `Closing Claude on channel` lands within 10 ms of the
    /// mirror's init, and the CLI is gone before its `launch_claude` even
    /// arrives).
    private var cachedInitResponse: [String: Any]?
    /// Mirror inits that arrived while `launchHeadlessChannel`'s own init was unanswered; answered from the cache when it lands.
    private var initsAwaitingHeadlessResponse: [(requestId: String, mirror: ObjectIdentifier)] = []
    private var headlessInitInFlight = false

    // MARK: - Frame cursor (#320)

    /// Names this shim's seq space; renewed on every `start()`. A re-attach whose
    /// cursor carries another epoch gets the full replay.
    private(set) var mirrorEpoch = UUID().uuidString
    /// The seq of the last frame stamped; every broadcast payload carries its own as `seq`.
    private(set) var mirrorSeq = 0
    /// Nil until a client that resumes attaches; then kept for the shim's life.
    private var mirrorRing: MirrorFrameRing?

    /// Stamps the next seq on `payload`, and buffers it while the ring exists.
    private func stampedForResume(_ payload: [String: Any], buffer: Bool = true) -> [String: Any] {
        mirrorSeq += 1
        var stamped = payload
        stamped["seq"] = mirrorSeq
        if buffer, mirrorRing != nil {
            let bytes = (try? JSONSerialization.data(withJSONObject: stamped).count) ?? 0
            mirrorRing?.append(seq: mirrorSeq, payload: stamped, liveChannel: channelId, bytes: bytes)
        }
        return stamped
    }

    /// The frames a re-attaching client missed, or why it must take the full replay.
    func resumeFrames(for cursor: MirrorResumeCursor) -> MirrorFrameRing.Resume {
        MirrorFrameRing.resume(ring: mirrorRing, epoch: cursor.epoch, currentEpoch: mirrorEpoch, since: cursor.seq,
                               latest: mirrorSeq, liveChannelOpen: liveChannelOpen && channelId != nil)
    }

    func attachMirror(_ mirror: any MirrorSink) {
        mirrors[ObjectIdentifier(mirror)] = MirrorClient(sink: mirror, channelId: nil)
        if mirror.resumesFromFrameCursor, mirrorRing == nil {
            mirrorRing = MirrorFrameRing(floor: mirrorSeq)
        }
        refreshOpenRedirect()
        logger.notice("[mirror] attached; \(self.mirrors.count) mirror(s) on this shim")
        checkForRemovedFolder()
    }

    /// Re-attaches a client whose page is still showing this session: binds its own
    /// channel at once (the kept page does not send `launch_claude` again), posts what
    /// it missed, then the `joinStatusFrames` a late launch gets. One
    /// main-actor call, so no live frame can land between the buffered ones.
    ///
    /// Outstanding dialog requests are not re-posted: one sent before the cursor is
    /// already in the page, and one sent after it is among `frames`.
    func resumeMirror(_ mirror: any MirrorSink, channelId ownChannel: String, frames: [MirrorFrameRing.Frame]) {
        mirrors[ObjectIdentifier(mirror)] = MirrorClient(sink: mirror, channelId: ownChannel)
        for frame in frames {
            post(Self.retargeted(frame.payload, from: frame.liveChannel, to: ownChannel), to: mirror)
        }
        for frame in Self.joinStatusFrames(channelId: ownChannel, permissionMode: permissionMode.rawValue) {
            post(frame, to: mirror)
        }
        refreshOpenRedirect()
        logger.notice("[mirror] resumed with \(frames.count) buffered frame(s); \(self.mirrors.count) mirror(s) on this shim")
    }

    /// Whether `inner` is the answer to an `apply_settings` or `set_model` request (CC 2.1.319).
    nonisolated static func changesAppliedSettings(_ inner: [String: Any]) -> Bool {
        guard inner["type"] as? String == "response",
              let kind = (inner["response"] as? [String: Any])?["type"] as? String
        else { return false }
        return kind == "apply_settings_response" || kind == "set_model_response"
    }

    /// Has every client but `writer` re-read the applied settings `writer` just changed. A page
    /// does not re-read them on another client's change, and a stale page sends its old
    /// Ultracode state back with its next effort pick.
    private func announceSettingsChange(except writer: RequestOwner) {
        if case .mirror = writer, let webView, let own = primaryOwnChannel {
            post(Self.syntheticConnectSnapshot(channelId: own), to: webView)
        }
        for (key, mirror) in mirrors {
            if case .mirror(let writerKey) = writer, writerKey == key { continue }
            // A client with no channel yet gets its own snapshot when it launches.
            guard let target = mirror.sink, let own = mirror.channelId else { continue }
            post(Self.syntheticConnectSnapshot(channelId: own), to: target)
        }
    }

    #if DEBUG
    /// Probe-only: one extension→webview frame, routed as if the extension had sent it.
    func _probeFromExtension(_ message: [String: Any]) {
        sendToWebView(message)
    }
    #endif

    /// Point this session's `open` at a Mac watching it, or back at this
    /// screen when none is. Called on every attach and detach, because that is
    /// the whole reason the address is a file and not an environment variable.
    private func refreshOpenRedirect() {
        if let host = mirrors.values.lazy.compactMap({ $0.sink?.openRedirectHost }).first {
            OpenRedirect.publish(key: openRedirectKey, host: host)
        } else {
            OpenRedirect.clear(key: openRedirectKey)
        }
        // The outbox is the script's gate, so it exists only while a client
        // that can take the bytes is attached.
        if mirrors.values.contains(where: { $0.sink?.acceptsFileTransfers == true }) {
            if openRedirectOutbox == nil {
                openRedirectOutbox = OpenRedirectOutbox(key: openRedirectKey) { [weak self] entry in
                    self?.shipToWatchingMac(entry)
                }
            }
        } else {
            openRedirectOutbox?.stop()
            openRedirectOutbox = nil
        }
    }

    /// Alive while a Mac is attached; see `OpenRedirectOutbox`.
    private var openRedirectOutbox: OpenRedirectOutbox?

    /// One request from the redirect script: a path or a URL, for the first
    /// attached Mac. With none left (the mirror went while the entry sat in
    /// the outbox) it opens here, which is what the script would have done.
    private func shipToWatchingMac(_ entry: String) {
        guard let sink = mirrors.values.lazy.compactMap({ $0.sink }).first(where: { $0.acceptsFileTransfers }) else {
            NSWorkspace.shared.open(entry.hasPrefix("/") ? URL(fileURLWithPath: entry) : URL(string: entry) ?? URL(fileURLWithPath: entry))
            return
        }
        if entry.hasPrefix("http://") || entry.hasPrefix("https://") || entry.hasPrefix("mailto:") {
            MirrorFileSender.sendURL(entry, to: sink)
        } else if !MirrorFileSender.send(path: entry, to: sink) {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry))
        }
    }

    func detachMirror(_ mirror: any MirrorSink) {
        let key = ObjectIdentifier(mirror)
        mirrors[key] = nil
        moveTrustViewerLeft(key)
        for requestId in pendingAlerts.detach(key) {
            // The extension would wait out its own timeout for an answer that cannot come.
            logger.notice("alert \(requestId, privacy: .public) dismissed: its client detached")
            sendNotificationResponse(requestId, button: nil)
        }
        requestOwners = requestOwners.filter {
            if case .mirror(let owner) = $0.value { return owner != key }
            return true
        }
        remoteMcpAuthRequests = remoteMcpAuthRequests.filter { $0.value != key }
        if mirrors.isEmpty {
            requestOwners.removeAll()
            quietSince = Date()
        }
        refreshOpenRedirect()
        logger.notice("[mirror] detached; \(self.mirrors.count) mirror(s) on this shim")
    }

    /// Sent to a client that attached with `"restart": true` when its session is restarted in place
    /// and already running again by the time the connection closes: re-attach now, do not offer Retry.
    static let sessionRestartingFrameType = "session_restarting"

    /// A stopped shim ends its mirrors' connections, so a Mac attached to it sees a drop instead of typing into nothing.
    /// With `reason`, each client is told why first (#278) instead of seeing a bare network drop.
    /// With `reattach`, a client that re-attaches by itself is told the session is restarting.
    private func disconnectMirrors(reason: String? = nil, reattach: Bool = false) {
        // Nothing to dismiss: the shim is stopping or gone, and a write now would hit a closed pipe.
        pendingAlerts = PendingUIAlerts()
        for client in mirrors.values {
            guard let connection = client.sink as? MirrorConnection else { continue }
            if let reason {
                connection.endFromServer(reason: reason)
            } else if reattach, connection.reattachesAfterRestart {
                connection.endForSessionRestart()
            } else {
                connection.cancelFromServer()
            }
        }
        mirrors.removeAll()
        requestOwners.removeAll()
        remoteMcpAuthRequests.removeAll()
    }

    /// What a client is told when this daemon session's shim dies: the shim's own fatal error when
    /// it reported one, otherwise how the process ended.
    static func sessionEndedReason(fatalError: String?, status: Int32, signaled: Bool) -> String {
        if let fatalError, !fatalError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return fatalError }
        return signaled ? "the session process was killed by signal \(status)"
                        : "the session process exited with status \(status)"
    }

    /// The synthetic `system/status` that sets a webview's permission-mode UI to the
    /// session's current mode. Built per channel because a mirror lives on its own channel id.
    nonisolated static func syntheticPermissionStatus(channelId: String, permissionMode: String) -> [String: Any] {
        syntheticStatus(channelId: channelId, ["permissionMode": permissionMode])
    }

    /// A `system/status` io_message on `channelId` carrying `fields`.
    nonisolated private static func syntheticStatus(channelId: String, _ fields: [String: Any]) -> [String: Any] {
        var status = fields
        status["type"] = "system"
        status["subtype"] = "status"
        return [
            "type": "from-extension",
            "message": [
                "type": "io_message",
                "channelId": channelId,
                "message": status,
                "done": false,
            ] as [String: Any],
        ]
    }

    /// What a client that joins late or resumes is sent on its own channel: the
    /// permission status, then the connect snapshot.
    nonisolated static func joinStatusFrames(channelId: String, permissionMode: String) -> [[String: Any]] {
        [syntheticPermissionStatus(channelId: channelId, permissionMode: permissionMode),
         syntheticConnectSnapshot(channelId: channelId)]
    }

    /// A `system/status` with `connectSnapshot: true`, on which the webview reads
    /// `get_applied_settings` (CC 2.1.319). The extension sends one only when the CLI connects;
    /// a client that joins later shows no Ultracode in the model pill and no Ultracode toggle
    /// until it gets one. No `permissionMode`: `syntheticPermissionStatus` sets the mode.
    nonisolated static func syntheticConnectSnapshot(channelId: String) -> [String: Any] {
        syntheticStatus(channelId: channelId, ["connectSnapshot": true])
    }

    /// Swaps the inner frame's top-level `channelId` from the live one to the target's own.
    nonisolated private static func retargeted(_ payload: [String: Any], from primary: String?, to mirrorChannel: String?) -> [String: Any] {
        guard let primary, let mirrorChannel,
              var inner = payload["message"] as? [String: Any],
              inner["channelId"] as? String == primary
        else { return payload }
        inner["channelId"] = mirrorChannel
        var out = payload
        out["message"] = inner
        return out
    }

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?

    /// Set when shim sends {"type":"ready"} — extension is activated and providers are set up.
    private var isReady = false

    /// The look the extension host wrote into `webview.html`. Nil until that
    /// assignment, or until `ready` when this extension never assigned one.
    private(set) var panelLook: WebViewLook?
    /// True once `panelLook` is the host's answer, including "there was none".
    private(set) var panelLookSettled = false
    /// Loads this process's page for a reported look. The view that owns the
    /// WKWebView sets it. Not cleared in `resetActivityState`: the host's
    /// decision outlives a turn, and a new host is a new `ShimProcess`.
    var loadEntryForLook: (@MainActor (WebViewLook) -> Void)?
    private var panelLookWaiters: [@MainActor (PanelLookOutcome) -> Void] = []
    /// Set when the wait was cancelled: a waiter added later is answered at once
    /// instead of waiting on a host that will never report.
    private var panelLookCancellation: PanelLookOutcome?
    /// `reloadWindow` restarts the session. One report is enough; the dying
    /// host can still be alive for the moment `stop` takes.
    private var didRequestWindowReload = false
    /// Messages queued before the shim is ready (flushed on "ready").
    private var pendingMessages: [[String: Any]] = []

    /// Accumulates partial lines from stdout (only accessed from readabilityHandler thread).
    private var stdoutLines = NDJSONLineAssembler()
    /// Descendant PIDs collected before termination, used for cleanup on unexpected exit.
    private var descendantPids: [pid_t] = []
    /// Channel ID from launch_claude.
    /// NOT for titles any more — those no longer go through the extension.
    private var channelId: String?
    /// True after an AI-generated title (or fallback) has been applied.
    /// Blocks raw webview title overwrites; the extension keeps re-sending
    /// stale internal titles unless we explicitly replace them.
    private var hasGeneratedTitle = false
    /// How many times this session has run title generation. Bounded by
    /// `SessionTitleGenerator.maxGenerations` — see that constant for why a
    /// single generation was the bug rather than the design.
    private var titleGenerationCount = 0
    /// True while a generation is running, so overlapping user prompts do not
    /// each spawn their own CLI.
    private var titleGenerationInFlight = false
    /// Latch for the one-time "budget spent" line. A separate flag rather than
    /// pushing `titleGenerationCount` past its cap — the counter means "how
    /// many generations ran" and a log latch must not redefine it.
    private var didLogTitleBudgetSpent = false
    /// True once a human has named this session via Rename. Suppresses every
    /// automatic title path for the rest of the session; loaded from
    /// `SessionTitleStore` on resume so it survives relaunch.
    private var userOwnsTitle = false
    /// True once this session's title was settled together with its worktree
    /// branch name. Suppresses regeneration — a title that already names the
    /// task in the branch's words can only drift from it — but, unlike
    /// `userOwnsTitle`, not a rename. Loaded from `SessionTitleStore` on resume.
    private var titleIsSettled = false
    /// Sliding window of recent user prompts (max 5), used as context for title generation.
    private var promptHistory: [String] = []
    /// Most recent user message text, used as fallback when AI generation doesn't respond.
    private var lastUserMessageText: String?
    /// Session ID from webview's update_session_state, used to persist generated titles.
    private var activeSessionId: String?
    /// Generated title waiting to be saved (when activeSessionId arrives after the title response).
    private var pendingGeneratedTitle: String?
    /// The Canopy-owned title currently applied to the native session row.
    private var generatedSessionTitle: String?

    private let writeQueue = DispatchQueue(label: "sh.saqoo.Canopy.shimWrite")

    /// All living ShimProcess instances (weak references, auto-removed on dealloc).
    @MainActor private static var instances = NSHashTable<ShimProcess>.weakObjects()

    /// Running and not being stopped on purpose.
    var isLive: Bool { process?.isRunning == true && !isIntentionalStop }

    /// When a turn last started, a permission request arrived, or the CLI last sent a frame (`SleepGuardPolicy.sessionHolds`).
    private var lastSessionActivityAt = Date.distantPast
    /// When a subagent's frame last arrived. Those frames do not set `isWorking`.
    private var lastSubagentFrameAt = Date.distantPast

    /// Busy for sleep and the reaper: a turn runs, or a subagent sent a frame since the last
    /// `result`, within the hour.
    /// A background agent that `pendingBackgroundTaskIds` misses (an SSH session, or one not
    /// launched with `run_in_background`) is held only by this.
    nonisolated static func busyForHolds(working: Bool, sinceSubagentFrame: TimeInterval) -> Bool {
        working || sinceSubagentFrame < SleepGuardPolicy.staleAfter
    }
    private var busyForHolds: Bool {
        Self.busyForHolds(working: isWorking, sinceSubagentFrame: Date().timeIntervalSince(lastSubagentFrameAt))
    }

    /// The Mac should stay awake for this session (`SleepGuard`). Rules in `SleepGuardPolicy.sessionHolds`.
    var holdsSystemAwake: Bool {
        isLive && SleepGuardPolicy.sessionHolds(
            working: busyForHolds, waitingOnHuman: !pendingPermissionRequestIds.isEmpty || lastAssistantHadAskUserQuestion,
            reconcilableBackgroundTasks: remoteHost == nil ? pendingBackgroundTaskIds.count : 0,
            sinceActivity: Date().timeIntervalSince(lastSessionActivityAt))
    }
    /// The extension version this shim started on; nil until it starts, or when unreadable.
    private(set) var extensionVersion: String?
    /// The extension folder this shim started on; a page for it must load from the same one.
    private(set) var extensionDirectory: URL?

    /// Whether any shim process is currently running. Used by AppDelegate's
    /// quit-time confirmation alert. `isIntentionalStop` shims are excluded —
    /// `proc.terminate()` is async, so `process.isRunning` lingers true for a
    /// few ms after `stop()` returns and would otherwise trip the prompt.
    @MainActor static var hasActiveSession: Bool {
        instances.allObjects.contains { $0.process?.isRunning == true && !$0.isIntentionalStop }
    }

    /// Number of currently running shim processes (excluding ones already in
    /// the middle of an intentional `stop()`).
    @MainActor static var activeCount: Int {
        instances.allObjects.filter { $0.process?.isRunning == true && !$0.isIntentionalStop }.count
    }

    /// Whether any running shim writes into this rate-limit record. The
    /// sidebar hides a remote account's block once its last session is gone;
    /// the record itself stays in the registry, so reopening a session on
    /// that account picks up where it left off. Read off `instances` rather
    /// than a counter each shim maintains, because a counter needs every
    /// teardown path to decrement and a missed one leaves a block forever.
    ///
    /// Compares KEYS, not records: `rateLimitAccount` appends to the registry
    /// on a miss, and this is called from a view body.
    @MainActor static func isWriting(to account: RateLimitAccount) -> Bool {
        let registry = SharedRateLimitData.shared
        return instances.allObjects.contains {
            guard case .resolved(let key) = $0.rateLimitBinding else { return false }
            return registry.canonicalKey(for: key) == account.key
                && $0.process?.isRunning == true && !$0.isIntentionalStop
        }
    }

    /// Synchronously stop any running shim that no `OpenSession` still
    /// owns (e.g. orphaned by an SSH reconnect mid-flight). Called as a
    /// cleanup pass from `applicationShouldTerminate` so leftover Node.js
    /// processes don't trigger a spurious "session still running" prompt
    /// at quit time.
    ///
    /// We can't use "webView detached from a window" as the orphan signal
    /// here: in the sidebar shell, inactive open sessions cache their
    /// WKWebView on `OpenSession.webView` with `.window == nil` — they're
    /// legitimate background sessions, not orphans, and killing them on
    /// quit would skip the terminate-confirmation alert. Ownership is the
    /// honest signal: a shim whose `boundSession` is gone, or whose
    /// `boundSession.shim` is now a *different* instance (SSH reconnect
    /// replaced it), is what we actually want to clean up.
    @MainActor static func stopOrphanedSessions() {
        for shim in instances.allObjects {
            let session = shim.boundSession
            if session == nil || session?.shim !== shim {
                shim.stop()
            }
        }
    }

    let workingDirectory: URL
    var resumeSessionId: String?
    /// True only for a shim built by `Coordinator.doReconnect`. Gates the
    /// `resumeSessionId` fallback in the exit forks so it applies to a genuine
    /// reconnect (whose CLI has not reported `activeSessionId` yet) and NOT to
    /// a first-time open of an existing remote session that dies before
    /// connecting — that must keep going straight to the crash/error path.
    var isReconnect: Bool = false
    /// See `OpenSession.resumeIdIsExistingTranscript`. Gates `CANOPY_REMOTE_RESUME`
    /// on the SSH path and `setsCoordinatorEnv` locally.
    ///
    /// The initializer parameter deliberately has NO default. The first
    /// revision had one, and `doReconnect` — which builds a shim on a real,
    /// CLI-reported session id — did not pass the flag, so every SSH reconnect
    /// fell back to `false` and silently opened a fresh conversation: this
    /// feature's own bug, on the one path that exists to resume. A `false`
    /// default makes "forgot" and "placeholder" the same token; there are two
    /// call sites, so requiring it costs nothing and turns the next miss into
    /// a compile error.
    let resumeIdIsExistingTranscript: Bool
    var model: String?
    var effortLevel: String?
    var permissionMode: PermissionMode
    var remoteHost: String?
    var customApi: ModelProvider?
    /// The login this session runs under; nil is the default one. Ignored for
    /// SSH remote sessions, whose CLI signs in on the other machine.
    let claudeAccount: ClaudeAccount?

    /// The rate-limit record this session's usage reports belong to. Rate
    /// limits are per account, and an SSH remote session's CLI may be signed
    /// in as a different account than this Mac (issue #214), so every write
    /// goes through this rather than a shared record. A local session resolves
    /// to `SharedRateLimitData.shared.local` in `init`; a remote session has
    /// its host's `.claude.json` read over SSH first and stays nil until that
    /// answers, dropping any usage that arrives in between — the resolve hop
    /// re-requests, and writing it into the wrong account is the bug this
    /// exists to prevent.
    ///
    /// Only the KEY is stored; the record is looked up on every write. That
    /// is what lets a host-keyed record (the SSH read failed) be folded into
    /// the account record a later session on the same host resolves — see
    /// `SharedRateLimitData.noteResolved` — without re-binding every shim.
    var rateLimitAccount: RateLimitAccount? {
        guard case .resolved(let key) = rateLimitBinding else { return nil }
        return SharedRateLimitData.shared.account(for: key)
    }

    /// The email `rateLimitAccount` belongs to, for a mirror client that files
    /// the numbers under it. Nil while unresolved, and for a `.host` key the
    /// registry has not yet folded into an email.
    var rateLimitEmail: String? {
        guard case .resolved(let key) = rateLimitBinding else { return nil }
        switch SharedRateLimitData.shared.canonicalKey(for: key) {
        case nil: return ClaudeAccountInfo.current()?.email
        case .email(let email)?: return email
        case .host?: return nil
        }
    }

    private enum RateLimitBinding {
        case unresolved
        case resolved(RateLimitAccount.Key?)
    }
    private var rateLimitBinding: RateLimitBinding = .unresolved
    /// Set once this shim has retried an empty `get_usage`, so a CLI that
    /// never has numbers costs one retry, not one a minute.
    private var retriedEmptyUsage = false

    // MARK: - Activity tracking (drives sidebar spinner via boundSession.isThinking)
    private var sessionTitle: String = ""
    private(set) var isWorking = false {
        didSet {
            if oldValue, !isWorking { quietSince = Date() }
            if oldValue != isWorking, !todoTracker.items.isEmpty { sendToWebView(todoTracker.frame(working: isWorking)) }
            // When Claude starts a new round (user submitted), clear any
            // outstanding AskUserQuestion asking state — the user already
            // responded, we're back to thinking.
            if isWorking && !oldValue {
                turnInterruptRecorded = false
                lastSessionActivityAt = Date()
                SleepGuard.reevaluateActive()
                lastAssistantHadAskUserQuestion = false
                // The turn is now known to have started — CLI frames are
                // flowing back through `trackWorkingState`, so the ordinary
                // `isWorking` guard is sufficient from here on. See
                // `phoneReplyInFlight`'s doc for why the gap before this
                // point needed its own latch.
                endPhoneReplyFlight()
                // The previous turn's streamed-event id is not this turn's.
                // **This is the only site that sees every start.** It was
                // first written into `trackWorkingState`'s assistant case,
                // where it was inert: a Mac-typed prompt sets `isWorking`
                // from the webview handler long before any CLI frame comes
                // back, so the `!isWorking` test was already false for every
                // ordinary turn — and a cancelled turn that never produces a
                // `result` left the flag true, so the NEXT turn skipped the
                // clear as well. That residual is what this placement closes.
                lastAssistantEventId = nil
                refreshAskingState()
                // Reconcile pending background tasks against the session
                // JSONL: only the ids whose `<task-notification>` has
                // landed in the log get cleared. Multi-bg-task case and
                // user-typed-while-bg case both resolve correctly — see
                // `reconcileCompletedBackgroundTasks(trigger:)`.
                if !pendingBackgroundTaskIds.isEmpty {
                    reconcileCompletedBackgroundTasks(trigger: .wake)
                }
            }
            boundSession?.isThinking = isWorking
            refreshWaitingState()
        }
    }

    /// Tool-use id assigned by Claude (`toolu_...`). Distinct from session id /
    /// request id — typealias kept private to lock that distinction at the
    /// signature level for every site that touches the pending-bg map.
    private typealias BackgroundTaskID = String

    /// JSONL byte position used as a *lower bound* for the completion scan.
    /// Same nominal type as a file size, but the units are bytes-in-JSONL —
    /// naming it apart from a generic `UInt64` prevents accidental mix-ups
    /// with timestamps, counts, or `tail.utf8.count` (which can diverge from
    /// the byte count when lossy UTF-8 inserts replacement characters).
    ///
    /// Internal, not private, only because `scannedByteCount` is internal for
    /// the probe and names it in its signature. The distinction it draws is
    /// for readers inside this file either way.
    typealias JSONLByteOffset = UInt64

    /// Outstanding `tool_use` ids whose call was either a `Bash` with
    /// `run_in_background:true` or an `Agent` with `run_in_background:true`.
    /// The CLI never streams the matching `<task-notification>` back through
    /// the io_message channel (verified empirically with bg-trace logging),
    /// so we can't watch for completion directly. Instead we scan the session
    /// JSONL from each launch's byte offset on the next `isWorking: false→true`
    /// transition, plus on an idle timer while nothing else is going to wake us
    /// — see `reconcileCompletedBackgroundTasks(trigger:)` for the full
    /// rationale. While the map is non-empty and `isWorking` is false, the
    /// sidebar shows the "waiting" hourglass.
    ///
    /// The value for each id is a *lower bound* on where that id's completion
    /// marker can appear in the JSONL — captured at detection time, then
    /// moved to each scan's end (see "advance after scan" below; normally
    /// forward, but it re-homes downward when the log is replaced). Three
    /// invariants make `min(values) → EOF` the tightest correct scan window:
    ///
    /// 1. Every pending id's completion marker (`<tool-use-id>X</tool-use-id>`,
    ///    written by the CLI to `queue-operation` / synthetic-user lines —
    ///    NEVER inside the assistant `tool_use` block, which uses the JSON
    ///    field `"id":"toolu_..."` and no tag wrapper) lies at a byte position
    ///    ≥ that id's recorded offset.
    /// 2. Therefore the marker lies at ≥ `min(values)` across all pending ids.
    /// 3. A re-insert under the same id would *raise* the recorded offset (the
    ///    file only grows), shrinking the scan window — so detection is
    ///    guarded by an `[id] == nil` check that locks the first sighting.
    ///
    /// The detection-time offset captures `current_size − SAFETY_MARGIN` to
    /// absorb a narrow race: a very fast bg task may finish and have its
    /// completion marker flushed BEFORE Swift gets around to processing the
    /// `assistant` io_message that started it. Without the margin, the
    /// captured offset would lie past the marker and the hourglass would
    /// stick. After each scan — a wake's OR an idle backstop tick's — we
    /// advance each remaining id's offset to the last whole line the scan
    /// consumed, since markers can't be in already-scanned bytes, so later
    /// scans only read incremental growth (otherwise a long-running bg task
    /// would re-scan the whole accumulated region every time). "Whole line"
    /// rather than "EOF" is what keeps invariant 1 true while the CLI is
    /// mid-append, which idle ticks made routine — see `readJSONLFromOffset`.
    ///
    /// A fixed-size tail (the original 32 KB) silently fails when Claude
    /// continues streaming heavy tool output between launch and the next
    /// scan: the completion marker scrolls off the tail and the hourglass
    /// sticks forever. The offset-tracked approach above is the fix.
    private var pendingBackgroundTaskIds: [BackgroundTaskID: JSONLByteOffset] = [:]

    /// What caused a `reconcileCompletedBackgroundTasks(trigger:)` pass. The
    /// only thing it decides is whether the JSONL-unreachable and read-failed
    /// branches may bulk-clear, and that difference is the whole reason the
    /// idle backstop is safe to add (issue #132).
    ///
    /// A wake means a new turn started — usually the user typing, though the
    /// CLI also wakes itself on a `<task-notification>`. Either way something
    /// moved, so bulk-clearing there trades an edge case (a bg task genuinely
    /// still running under an SSH remote, whose JSONL lives on the other
    /// machine) for a guarantee that the hourglass can't stick forever on
    /// sessions we can't reconcile. The idle backstop fires on a timer with
    /// nothing behind it at all: the same bulk-clear would fire ~15 s after
    /// the launching turn ends, on exactly those unreconcilable sessions, so
    /// the hourglass would never survive long enough to mean anything there.
    /// Hence idle passes only ever clear ids the scan positively matched, and
    /// no-op when there is nothing to scan.
    ///
    /// Internal rather than private so `_SidebarLogicProbe` can pin these
    /// values. Be clear about what that buys: the probe pins the POLICY, and
    /// the two `guard trigger.allowsBulkClear else … return` statements that
    /// APPLY it are inside private instance methods the probe cannot reach.
    /// Deleting one of those guards leaves every assertion green and breaks
    /// SSH sessions silently, which is exactly the failure the policy exists
    /// to prevent — so treat those two guards as untested, not as covered.
    enum BackgroundReconcileTrigger {
        /// `isWorking: false→true`. Usually a new turn — the user typing,
        /// or the CLI answering its own `<task-notification>`. On `--resume`
        /// the CLI's replay of historical `assistant` messages drives it too,
        /// which is not a turn at all; harmless, because the map is empty
        /// then and the reconcile is guarded on it being non-empty.
        case wake
        /// The idle timer below, with `isWorking` false the whole time.
        case idleBackstop

        var allowsBulkClear: Bool {
            switch self {
            case .wake: true
            case .idleBackstop: false
            }
        }

        /// Names the path in the `[bg]` log lines, so "cleared at the start
        /// of a turn" and "cleared by the timer, because that turn's scan
        /// missed it" stay distinguishable. Issue #132 was diagnosed off a
        /// single `wake jsonl-cleared` line whose `bytes=` was implausibly
        /// small; the label exists so that kind of reading still works now
        /// that two paths can emit the line.
        ///
        /// `switch`, not `self == .wake ? …`, for both properties: a third
        /// trigger added later would inherit the ternary's negative branch
        /// silently, and while that is the SAFE default for `allowsBulkClear`
        /// it is a WRONG log label — mislabelling is worse than no label,
        /// because the log is what this subsystem is diagnosed from. Same
        /// reasoning as `MacroPadStatus.Keys` in CLAUDE.md: make dropping a
        /// case a compile error.
        var logLabel: String {
            switch self {
            case .wake: "wake"
            case .idleBackstop: "idle"
            }
        }
    }

    /// Repeating idle reconcile, live while `!isWorking &&
    /// !pendingBackgroundTaskIds.isEmpty` — the same condition that sets
    /// `isWaiting`, armed and torn down from `refreshWaitingState()` so the
    /// timer's lifetime is tied to the state it exists to correct rather than
    /// to a set of call sites that can drift apart from it. Not quite "while
    /// the hourglass is on screen": `SessionActivity` ranks `.error`,
    /// `.asking` and `.working` (which `.spawning` also produces) above
    /// `.background`, and a session with no `boundSession` has nowhere to
    /// draw at all, so the timer's condition is a superset of what is drawn.
    ///
    /// Why it has to exist: the wake path notices completion only at the START
    /// of the next turn, and the wake triggered by a task's own
    /// `<task-notification>` can race the CLI's flush of the matching
    /// `<tool-use-id>` marker. When it loses that race the reconcile lands one
    /// turn late — and if the session then goes quiet, "one turn late" means
    /// "until a human types in it again" (observed: 32 minutes, issue #132).
    ///
    /// What it covers is precisely "the wake missed a marker that IS in the
    /// log", whatever the reason it missed it. What it cannot cover is a
    /// task whose marker is never written at all (abandoned, or
    /// TaskStop-killed), or drift in the `<tool-use-id>` wrapper itself —
    /// the backstop reads that through the same `jsonlTailHasCompletion` the
    /// wake does, so it fails identically. In particular it does NOT rescue
    /// ack-wording drift, whose victims are exactly the TaskStop-killed
    /// launches that write no marker; only the parser can cover that.
    ///
    /// A self-rescheduling `DispatchWorkItem` on the main queue, not a `Timer`
    /// and not a `DispatchSourceTimer`: unlike a runloop timer it still fires
    /// during the tracking modes (live window resize, open menu) — exactly when
    /// someone is looking at the sidebar.
    private var bgIdleBackstop: DispatchWorkItem?

    /// True between an idle backstop dispatching its read and that read's
    /// result being applied, so a tick skips rather than stacking a second
    /// read behind a slow one. Guards idle against idle ONLY: a wake is a
    /// discrete event that happens as often as turns do, so its reads are
    /// left free to overlap (with each other, and with an idle read) the way
    /// they always have — it is the repeating timer that would pile up.
    private var bgIdleBackstopReadInFlight = false

    /// Idle reconcile period. Low frequency on purpose: while the session is
    /// idle the JSONL barely grows, and each pass reads only from the stored
    /// per-id offset forward. The FIRST pass after a launch is the expensive
    /// one — it arms only once the launching turn ends, and reads from
    /// `rawSize − bgScanSafetyMarginBytes`, so it covers that 1 MB margin
    /// PLUS everything the rest of that turn appended — and a pass after it
    /// usually reads only what was appended since, because the scan advances
    /// the offsets. "Usually": the advance stops at the last newline, so a
    /// trailing line still being written holds the offset where it is and
    /// the next pass re-reads it, bounded by that line's length.
    ///
    /// The file read is off-main. What runs ON main per tick is
    /// `sessionJSONLPath()` — one `fileExists` on the remembered path once it
    /// has resolved, but a full `scanForTranscript` (a directory listing plus
    /// a stat per project folder) on every tick while it has NOT, because only
    /// hits are remembered — and then, in
    /// `applyBgReconcile`, one `jsonlTailHasCompletion` substring search over
    /// the whole scanned region PER PENDING ID. That search is the dominant
    /// cost, and on the first pass it runs over the megabyte above.
    ///
    /// The user-visible cost of the interval is how long a finished bg task
    /// can keep showing the hourglass — 15 s reads as "it noticed", where a
    /// minute reads as "it's stuck".
    private static let bgIdleBackstopInterval: TimeInterval = 15.0

    /// Maps a pending bg launch's `toolu_…` id to the CLI-side opaque
    /// `task_id` (e.g. `b5nt1jeth`) captured from the launch's initial
    /// `tool_result` ack ("Command running in background with ID: <task_id>.
    /// Output is being written to..."). The CLI's `<task-notification>`
    /// completion path uses `task_id` as the primary key AND emits
    /// `<tool-use-id>toolu_…</tool-use-id>` markers on natural completion.
    /// But `TaskStop`-triggered kills DO NOT emit any `<task-notification>`
    /// (verified against a live trace of three consecutive `wrangler dev`
    /// TaskStops, zero completion markers), and the TaskStop tool_use's
    /// own `toolu_…` id identifies the TaskStop call, not the launch it
    /// targets; the only field on TaskStop that points at the original
    /// launch is `input.task_id` (CLI-side opaque id) — hence the
    /// reverse-lookup map. Without it every `wrangler dev` restart would
    /// leave the hourglass on until Canopy restart. See issue #90.
    ///
    /// Cleared alongside `pendingBackgroundTaskIds` in
    /// `resetActivityState()` so shim crash / SSH reconnect can't leak
    /// stale mappings into the next session.
    private var bgTaskIdMap: [BackgroundTaskID: String] = [:]

    /// Every `toolu_…` id that already existed in the session JSONL when this
    /// shim spawned. On `--resume`, the CLI re-emits historical `assistant`
    /// io_messages through the same io_message stream that carries live
    /// events — `detectBackgroundTaskLaunch` can't tell them apart from the
    /// payload alone. Any bg tool_use whose id is in this set is a replay,
    /// not a fresh launch, and must NOT be added to `pendingBackgroundTaskIds`:
    /// - If it already completed, its `<tool-use-id>` marker lives at a low
    ///   JSONL offset that a reconcile scan (bounded at `rawSize - 1MB` at
    ///   detection time, i.e. ~EOF at replay) will never reach → the entry
    ///   would stick forever.
    /// - If it was abandoned (process died without the CLI writing a
    ///   `task-notification`, or the earlier shim was killed mid-flight),
    ///   the marker never gets written at all → same stuck-forever outcome.
    /// Snapshotting the historic ids at spawn side-steps both cases.
    ///
    /// The extractor read is bounded at `historicJsonlBound` — bytes appended
    /// AFTER spawn are LIVE events (this shim's own turns) and must not be
    /// counted as historic, or a genuinely running bg task would be silently
    /// skipped by `detectBackgroundTaskLaunch` and the hourglass would fail
    /// to appear at all.
    private var historicToolUseIds: Set<BackgroundTaskID> = []

    /// Byte position marking the JSONL EOF at shim spawn. The historic-id
    /// scan reads bytes [0, bound) only — anything at or after this offset
    /// is a live event written by the current shim. Snapshotted synchronously
    /// in init (a cheap `attributesOfItem` call) so the async loader has a
    /// stable boundary even if the CLI starts appending immediately.
    private var historicJsonlBound: JSONLByteOffset = 0

    /// Tracks Agent tool subagent activity for the native CLI-style task
    /// list. Snapshots are pushed to `statusBarData.subagents` on change.
    /// Its running background agents also reach the session's job bars (`syncAgentJobs`).
    private var subagentTracker = SubagentTracker() {
        didSet { syncAgentJobs() }
    }

    /// The background agents last handed to `JobWatcher.syncAgents`; nil until the first sync,
    /// so a new shim also ends the agent jobs a dead CLI left running.
    private var syncedAgentIds: [String]?
    /// The session id `syncedAgentIds` went to; a new id (a cleared conversation) ends the old one's jobs.
    private var syncedAgentResumeId: String?

    /// Shows each running background subagent as an uncounted job on the sidebar row, so its
    /// bar does not depend on the model registering it with `canopyctl job watch`. Only where
    /// `JobWatcher` runs (the daemon); a row that leaves the running set marks its job done.
    private func syncAgentJobs() {
        let running = Self.agentJobInput(subagentTracker.rows)
        let ids = running.map(\.toolUseId)
        guard !agentJobsAwaitHistory, JobWatcher.shared.isStarted, remoteHost == nil,
              let resumeId = boundSession?.resumeId,
              ids != syncedAgentIds || resumeId != syncedAgentResumeId else { return }
        if let old = syncedAgentResumeId, old != resumeId { JobWatcher.shared.syncAgents(resumeId: old, running: []) }
        (syncedAgentIds, syncedAgentResumeId) = (ids, resumeId)
        JobWatcher.shared.syncAgents(resumeId: resumeId, running: running)
    }

    /// True while the historic-id loader runs: a `--resume` replays old Agent launches as live
    /// rows until it lands, and those must not become bars.
    private var agentJobsAwaitHistory = false

    /// The rows that get a job bar: background agents still running.
    nonisolated static func agentJobInput(_ rows: [SubagentInfo]) -> [(toolUseId: String, label: String)] {
        rows.filter { $0.runInBackground && $0.isRunning }.map { ($0.id, $0.label) }
    }

    /// Which subagent frames mirror pages, Mac and phone, receive; see `MirrorSubagentFilter`.
    private var mirrorSubagentFilter = MirrorSubagentFilter()

    /// True when the most recent assistant message contained a
    /// `tool_use` block whose name is `AskUserQuestion`. Drives `isAsking`
    /// once the result event fires and `isWorking` goes false.
    private var lastAssistantHadAskUserQuestion = false

    // MARK: - Prompt-cache keep-alive

    /// Refresh accounting. See `KeepAliveGate` for the rules and
    /// `KeepAliveCoordinator` for the clock.
    private var keepAliveGate = KeepAliveGate()

    /// Set between injecting the refresh turn and its `result`. Distinct
    /// from `keepAliveEchoSeen`: this one means "we sent something", which
    /// is what the interlocks and the watchdog care about.
    private var keepAliveInFlight = false

    /// Set once the CLI has echoed our injected prompt back. This is the
    /// positive evidence that the turn now streaming is ours: a keep-alive turn
    /// is an ordinary model turn with an ordinary model id and no
    /// distinguishing mark at all. The echo, whose text we chose, is the only
    /// thing that can be matched, so nothing downstream of it may be swallowed
    /// until it has arrived.
    private var keepAliveEchoSeen = false

    /// Watchdog for a refresh that never completes. Without it the latch
    /// would hold and the next REAL turn's messages would be swallowed —
    /// far worse than a missed refresh.
    private var keepAliveTimeout: DispatchWorkItem?

    /// Monotonic flight id, captured by value in the watchdog so a
    /// dequeued-but-stale watchdog can tell it is not this flight's.
    /// `DispatchWorkItem.cancel()` cannot interrupt an item already
    /// dequeued.
    private var keepAliveGeneration = 0

    /// Generous relative to a one-token reply, because the cost of being
    /// wrong is asymmetric: unlatching early hands the rest of our own turn
    /// to the trackers and the screen, while a real turn queued behind a
    /// slow one still completes normally either way. A cold CLI answering a
    /// 200K-token context can take tens of seconds before its first token.
    private static let keepAliveTimeoutSeconds: TimeInterval = 120

    /// Why a refresh is declined right now, or nil when one is due.
    ///
    /// Ordered cheapest first, with the shim-state checks ahead of
    /// `KeepAliveGate` so the pure type never has to be told about process
    /// state.
    func keepAliveIneligibilityReason(now: Date, interval: TimeInterval, rateLimitPct: Int) -> String? {
        if channelId == nil { return "no channelId (session not launched yet)" }
        if isWorking { return "session busy" }
        if keepAliveInFlight { return "keep-alive already in flight" }
        // A keep-alive reading `isWorking == false` inside the network round
        // trip between `requestPhoneReply` injecting and the CLI's frames
        // coming back through `trackWorkingState` (see `phoneReplyInFlight`'s
        // doc) would inject a refresh on top of the reply, and the two
        // turns' frames would be misattributed between the latch and the
        // trackers. A due keep-alive is
        // most likely exactly when this fires: a reply arrives after the
        // 50-minute idle window that made the refresh due in the first place.
        if phoneReplyInFlight { return "phone reply in flight" }
        // **A raised hand is an IDLE state, and a refresh would answer it.**
        // `isWorking` is false while the model waits for a permission
        // decision or an AskUserQuestion reply, so without this the user
        // walks away from a question and, 50 minutes later, Canopy submits
        // `[Canopy keep-alive] …` as the answer. The model replies, the
        // question is consumed, and both turns are hidden live and
        // stripped from replay — so the user returns to a transcript showing
        // their question followed by nothing, with no log line that would
        // let anyone reconstruct it.
        if !pendingPermissionRequestIds.isEmpty { return "permission request outstanding" }
        if lastAssistantHadAskUserQuestion { return "session is awaiting a user answer" }
        // Both flags mean "awaiting a TRACKED answer", not "awaiting a
        // human" in general: a model that ends its turn with a plain-text
        // question sets neither, and a refresh 50 minutes later is answered
        // "OK" into a context the user cannot see. Nothing is destroyed
        // there — no pending request is consumed and their next message
        // still lands — so it is recorded rather than guarded against.
        return keepAliveGate.ineligibilityReason(
            now: now,
            interval: interval,
            rateLimitPct: rateLimitPct,
            hasCustomApi: Self.sessionUsesCustomEndpoint(customApi)
        )
    }

    /// Short session identity for the keep-alive log lines. Without it, six
    /// panes produce six indistinguishable `keep-alive …` lines and a
    /// morning-after `log show` cannot say which session went cold. The
    /// resumeId is a CLI-generated UUID, not a path, so a prefix of it is
    /// safe to log `.public`; `?` covers a shim whose id has not been
    /// backfilled yet.
    var keepAliveLogLabel: String {
        guard let id = resumeSessionId, !id.isEmpty else { return "?" }
        return String(id.prefix(8))
    }

    /// True when this session's CLI is talking to something other than the
    /// subscriber endpoint, and so probably has the 5-minute cache window
    /// rather than the 1-hour one the keep-alive defends.
    ///
    /// Two sources, because the UI is only one of them. `.isEnabled` rather
    /// than mere presence, since `applyCustomApiEnvironment` only routes a
    /// session to the provider when its baseURL is non-empty — testing
    /// presence declined a selected-but-empty provider forever, on a session
    /// that actually runs on ordinary subscriber auth. And the **inherited
    /// environment**, because the shim is spawned from
    /// `ProcessInfo.processInfo.environment` wholesale: a Canopy launched
    /// from a shell that exports `ANTHROPIC_BASE_URL` hands that straight to
    /// the CLI while `customApi` stays nil, so the gate called it a
    /// subscriber and refreshed hourly against a 5-minute window — buying a
    /// full cache write every time, which is this feature's own cost
    /// inverted. Launching from a terminal is exactly how it is developed.
    ///
    /// Deliberately conservative: a base URL could be a transparent proxy to
    /// Anthropic with the 1h window intact, and this declines it until
    /// `KeepAliveGate.observedTTL` reads 1h off the wire.
    /// Declining wrongly costs one cache miss; permitting wrongly bills
    /// every hour, forever, on a machine nobody is watching.
    /// `nonisolated` so the out-of-session generators can ask it. They run
    /// off the main actor and `ShimProcess` is main-actor-isolated only by
    /// inference from `WKScriptMessageHandler`; this reads `ProcessInfo` and a
    /// value type and touches no instance state.
    nonisolated static func sessionUsesCustomEndpoint(_ customApi: ModelProvider?) -> Bool {
        if customApi?.isEnabled == true { return true }
        let inherited = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"]
        return !(inherited ?? "").isEmpty
    }

    /// **Called at the START of a request, never at a turn's end, and that
    /// is the whole correctness argument.** A prompt-cache entry's lifetime runs
    /// from the start of the request that writes or reads it, and generation
    /// time counts against it (Anthropic's prompt-caching reference). A
    /// Claude Code turn routinely runs many minutes, so stamping at `result`
    /// would over-estimate the entry's remaining life by the turn's whole
    /// duration and the refresh would land after the window had already
    /// lapsed — the feature silently failing at its only job, on exactly the
    /// long agentic turns Canopy exists for. An earlier revision did stamp
    /// at turn end and called the error "seconds"; it is minutes.
    ///
    /// Stamping at submission is conservative in the safe direction: an
    /// agentic turn issues many requests and each one re-arms the entry, so
    /// the true expiry is later than this estimate. The cost of being early
    /// is one extra refresh; the cost of being late is the miss this exists
    /// to prevent. `trackCacheWindow` closes most of that gap by stamping
    /// again at each request's `message_start`.
    private func noteApiActivity() {
        keepAliveGate.noteActivity(at: Date())
    }

    /// What one webview-bound frame says about the prompt-cache window.
    /// Pure, so the probe can pin the frame selection without a shim.
    enum CacheWindowReading: Equatable {
        /// A main-conversation API request just started (`message_start`).
        case requestStarted
        /// A main-conversation `assistant` frame carried usage; the payload
        /// is `KeepAliveGate.observedTTL(inUsage:)`'s reading, nil when the
        /// request wrote nothing to the cache.
        case usage(KeepAliveGate.ObservedCacheTTL?)
    }

    /// Classify one frame for `trackCacheWindow`. Nil for anything that
    /// says nothing about the window.
    ///
    /// The TTL is read off main-conversation `assistant` frames only: a
    /// subagent's `usage` describes the subagent's own prefix, which can be
    /// on a different window from the conversation this defends.
    /// `message_start` needs no such guard — the CLI hardcodes
    /// `parent_tool_use_id: null` on every `stream_event`, and subagent
    /// traffic is routed out as `assistant` / `user` frames instead (see the
    /// guard's comment in `extractStatusData`).
    static func cacheWindowReading(_ message: [String: Any]) -> CacheWindowReading? {
        guard message["type"] as? String == "from-extension",
              let nested = message["message"] as? [String: Any],
              nested["type"] as? String == "io_message",
              let ioMsg = nested["message"] as? [String: Any]
        else { return nil }
        switch ioMsg["type"] as? String {
        case "stream_event":
            guard let event = ioMsg["event"] as? [String: Any],
                  event["type"] as? String == "message_start"
            else { return nil }
            return .requestStarted
        case "assistant":
            // `<synthetic>` marks a reply the CLI wrote itself, not an API response.
            guard isMainConversationMessage(ioMsg),
                  let msg = ioMsg["message"] as? [String: Any],
                  msg["model"] as? String != "<synthetic>",
                  let usage = msg["usage"] as? [String: Any]
            else { return nil }
            return .usage(KeepAliveGate.observedTTL(inUsage: usage))
        default:
            return nil
        }
    }

    /// Feed `KeepAliveGate` the two things the wire says about the cache
    /// window: which TTL the API granted, and when each request went out.
    ///
    /// Deliberately its own tracker rather than a branch of
    /// `extractStatusData`, which returns early without a `statusBarData`
    /// — the gate must not depend on the status bar being mounted. It also
    /// runs AHEAD of `consumeKeepAliveTraffic`, so a refresh's own frames
    /// feed it: the reasoning is at the pipeline site.
    ///
    /// The per-request stamp is on `message_start`, which the CLI emits
    /// once per API request within a turn. `noteApiActivity` at submission
    /// already covers the turn's FIRST request; a long agentic turn issues
    /// many more, and the entry's lifetime runs from the last of them.
    /// Without this stamp a 30-minute turn was declared stale 30 minutes
    /// before it was, costing one refresh per long turn. The frame arrives
    /// one time-to-first-token after the request started, which puts the
    /// estimate late by seconds against a four-minute margin.
    private func trackCacheWindow(_ message: [String: Any]) {
        switch Self.cacheWindowReading(message) {
        case .requestStarted:
            keepAliveGate.noteRequestStarted(at: Date())
        case .usage(let reading):
            let before = keepAliveGate.observedTTL
            keepAliveGate.noteObservedTTL(reading)
            if let after = keepAliveGate.observedTTL, after != before {
                // `notice`, because a 5m reading switches the refresh off
                // for the rest of this shim and every later decline is
                // logged at `debug` by the coordinator; this line is the one
                // archived trace of why.
                logger.notice("keep-alive \(self.keepAliveLogLabel, privacy: .public): cache window measured as \(after == .oneHour ? "1h" : "5m", privacy: .public)\(after == .fiveMinutes ? " — refresh off until a 1h reading arrives" : "", privacy: .public)")
            }
        case nil:
            break
        }
    }

    /// Submit the prompt the user typed on the launch screen, if there is one.
    ///
    /// Unlike the keep-alive, this one is **not** synthetic and nothing
    /// downstream swallows it. The user typed it and expects to see it; it is
    /// their first turn, merely submitted from a different text field. So no
    /// echo tracking, no replay filter, and no interlock against the
    /// keep-alive: those exist to hide a turn, and hiding this one would be
    /// the bug.
    ///
    /// Clearing `pendingInitialPrompt` on the session is the whole idempotence
    /// guarantee, and it has to live there rather than in a flag on `self`:
    /// `init` is re-emitted by every ordinary turn and by a `/model` switch
    /// (measured — see the swallow branches), and a reconnect builds a new
    /// `ShimProcess` against the same `OpenSession`, so a per-process flag
    /// would resubmit the prompt after an SSH drop.
    func sendPendingInitialPrompt() {
        // Split rather than one `guard`, because a single silent return cannot
        // tell "this session has no prompt" (the ordinary case, every session
        // not started from the launcher) from "the prompt is there and we are
        // dropping it" (a bug). A reviewer named this and it was deferred; the
        // first end-to-end GUI test then hit exactly the second case with no
        // log line to say which guard had fired.
        guard let session = boundSession else {
            logger.notice("initial prompt: no bound session at init — a prompt, if any, is unreachable")
            return
        }
        guard let launchPrompt = session.pendingInitialPrompt else { return }
        let prompt = launchPrompt.text
        guard let channelId else {
            logger.notice("initial prompt: deferred, no channelId yet")
            return
        }
        session.pendingInitialPrompt = nil
        if let replyId = session.pendingInitialPromptReplyId {
            session.pendingInitialPromptReplyId = nil
            controlTurnReplyId = replyId
        }

        sendToShim([
            "type": "webview_message",
            "message": [
                "type": "io_message",
                "channelId": channelId,
                "done": false,
                "message": [
                    "type": "user",
                    "session_id": "",
                    "origin": ["kind": "human"] as [String: Any],
                    "parent_tool_use_id": NSNull(),
                    "uuid": UUID().uuidString.lowercased(),
                    "message": [
                        "role": "user",
                        "content": launchPrompt.contentBlocks(),
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ])
        // This bypasses `userContentController`, which is where every OTHER
        // user turn is booked in — so the same bookkeeping has to happen here
        // or the turn does not exist as far as the rest of Canopy is concerned.
        // Without it `promptHistory` stays empty (so the title generator is
        // seeded with nothing — on the one prompt this whole feature is about).
        //
        // `isWorking` for the same reason: a real turn is now in flight, and
        // `requestKeepAlive` guards on `!isWorking` while
        // the sidebar dot and the MacroPad LED read it. `phoneReplyInFlight`'s
        // doc already warns that `sendToShim` "writes straight to the shim's
        // stdin and never touches that path" — this is that call site.
        // The three silent `return`s above and this line are what make the
        // path observable at all. Its absence — with no "deferred" and no "no
        // bound session" either — is what says the function was never called,
        // which is the shape the init deadlock had. Length only, never the
        // text.
        logger.notice("initial prompt: submitted, \(prompt.count, privacy: .public) chars, \(launchPrompt.images.count, privacy: .public) images")
        isWorking = true
        // Same reason: `KeepAliveGate` declines with "no API activity yet —
        // nothing cached to keep" while `lastActivityAt` is nil, and nothing
        // else would ever set it for a session whose only turn came from here.
        noteApiActivity()
        // An images-only first turn has no text to seed titling with.
        if !prompt.isEmpty {
            promptHistory.append(prompt)
            promptHistory = Self.trimmedPromptHistory(promptHistory)
            lastUserMessageText = prompt
            maybeGenerateTitle()
        }

        // `.private` on the text: it is verbatim user content, and these lines
        // reach disk. The length is public because "did it send" and "did it
        // send everything" are the two questions this line has to answer.
        // "queued", not "submitted": `sendToShim` hands off to a write queue and
        // can also buffer into `pendingMessages` before the shim is ready, so a
        // failure surfaces later, from `writeToStdin`, at `.error`.
        logger.notice("initial prompt: queued \(prompt.count, privacy: .public) chars, \(launchPrompt.images.count, privacy: .public) images")
    }

    /// Inject one refresh turn.
    ///
    /// The payload was captured field-for-field from a genuine webview→host
    /// prompt, because the extension is stricter than the documented
    /// `{type, message}` core suggests. `origin.kind` stays "human" because
    /// that is the only value the path is known to accept.
    ///
    /// This is NOT a fork — it is an ordinary turn in the main conversation,
    /// and that is deliberate: only a turn on the main conversation is
    /// guaranteed to hit the exact cached prefix the next real turn will use,
    /// which is the entire point.
    ///
    /// The price of using the main conversation is that the turn is
    /// permanent: it is in the JSONL and in the model's context from here
    /// on. Roughly forty tokens each, so an overnight run adds a few
    /// hundred — negligible against the 200K it is protecting, but real,
    /// and the reason `KeepAliveGate.promptText` explains itself to a
    /// reader.
    func requestKeepAlive(at now: Date) {
        // The coordinator checks the full gate one line before calling, so
        // this is not a live race — it is a self-guard, so "never injected
        // into a busy shim or on top of another keep-alive" is a property of
        // the method rather than of its single current call site. The
        // time-and-quota half stays with the caller, which owns the clock.
        // The asking checks are here and not only in the gate on purpose:
        // every other interlock costs money when violated, and this one
        // destroys conversation state — it answers a question the user was
        // asked. A second call site added later must not be able to inherit
        // the cheap invariants and silently lose the expensive one.
        guard !keepAliveInFlight, !isWorking,
              pendingPermissionRequestIds.isEmpty, !lastAssistantHadAskUserQuestion
        else {
            logger.error("keep-alive \(self.keepAliveLogLabel, privacy: .public): refused — shim state changed since the gate ran")
            return
        }
        guard let channelId else {
            logger.error("keep-alive \(self.keepAliveLogLabel, privacy: .public): refused — no channelId")
            return
        }
        keepAliveInFlight = true
        keepAliveEchoSeen = false
        keepAliveGate.noteKeepAliveSent(at: now)

        sendToShim([
            "type": "webview_message",
            "message": [
                "type": "io_message",
                "channelId": channelId,
                "done": false,
                "message": [
                    "type": "user",
                    "session_id": "",
                    "origin": ["kind": "human"] as [String: Any],
                    "parent_tool_use_id": NSNull(),
                    "uuid": UUID().uuidString.lowercased(),
                    "message": [
                        "role": "user",
                        "content": [["type": "text", "text": KeepAliveGate.promptText]],
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ])
        // `notice`, not `info`: `info` is never archived, and "did it run
        // last night?" is precisely the question this subsystem exists to
        // let someone answer the morning after.
        logger.notice("keep-alive \(self.keepAliveLogLabel, privacy: .public) #\(self.keepAliveGate.sentCount, privacy: .public) injected")

        keepAliveTimeout?.cancel()
        keepAliveGeneration &+= 1
        let generation = keepAliveGeneration
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.keepAliveInFlight, self.keepAliveGeneration == generation else { return }
            self.endKeepAliveFlight()
            // Error, not warning: the refresh silently not happening is
            // indistinguishable from it working, right up until the bill.
            logger.error("keep-alive \(self.keepAliveLogLabel, privacy: .public): no result after \(Self.keepAliveTimeoutSeconds)s — unlatched")
        }
        keepAliveTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepAliveTimeoutSeconds, execute: timeout)
    }

    // MARK: - Phone reply

    /// Set the instant a reply is injected, cleared once the turn is known
    /// to have started or finished. `isWorking` alone cannot guard
    /// re-entrancy here: it flips true only when the CLI's own
    /// `assistant`/`stream_event` frames come back through
    /// `trackWorkingState` (a network round trip after injection), while a
    /// real webview submission sets it SYNCHRONOUSLY the instant the
    /// webview posts, inside `userContentController`. `sendToShim` writes
    /// straight to the shim's stdin and never touches that path, so two
    /// phone replies sent in quick succession would both see `isWorking ==
    /// false` and both be injected, permanently, into the transcript.
    /// Do not delete this as redundant with `isWorking` — that is exactly
    /// the asynchrony it exists to cover.
    private var phoneReplyInFlight = false
    /// The text `submitIfIdle` sent and its callback, until this CLI confirms it or is gone.
    private var awaitedStart: (text: String, onStarted: @MainActor () -> Void)?

    private func confirmAwaitedStart() {
        let onStarted = awaitedStart?.onStarted
        awaitedStart = nil
        onStarted?()
    }

    /// The CLI's echo of a prompt with exactly `text` in the main conversation.
    nonisolated static func echoes(_ text: String, _ ioMsg: [String: Any]) -> Bool {
        guard ioMsg["parent_tool_use_id"] as? String == nil, let message = ioMsg["message"] as? [String: Any] else { return false }
        let blocks = message["content"] as? [[String: Any]] ?? []
        let joined = message["content"] as? String
            ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        return joined.trimmingCharacters(in: .whitespacesAndNewlines) == text
    }

    /// Watchdog for a reply injected but never acknowledged by the CLI —
    /// same shape and cancellation discipline as `keepAliveTimeout`, guarding
    /// the same failure mode. Without it, an injection that draws no CLI
    /// activity at all (a crash, a stdin write that never reaches the CLI,
    /// anything short of the turn actually starting) leaves
    /// `phoneReplyInFlight` latched forever — none of its three clear paths
    /// (`isWorking` flipping true, the `result` backstop, or a reconnect's
    /// `resetActivityState`) ever fires — and `ineligibilityReasonForReply`
    /// holds every later reply from that shim in the queue until it fills,
    /// which before the queue landed was an outright permanent refusal.
    private var phoneReplyTimeout: DispatchWorkItem?

    /// Monotonic flight id, same purpose as `keepAliveGeneration`: captured
    /// by value so a watchdog already dequeued when a later flight starts
    /// can tell it is stale rather than clearing that later flight's latch.
    private var phoneReplyGeneration = 0

    /// 120s, matching `keepAliveTimeoutSeconds`: a reply is injected on the
    /// exact same wire path as a keep-alive (`sendToShim` writing a synthetic
    /// `user` io_message), so it can run cold for the same reason —
    /// a large cached context can take tens of seconds to produce a first token.
    private static let phoneReplyTimeoutSeconds: TimeInterval = 120

    /// Why a phone reply cannot be injected right now, or nil when it can.
    ///
    /// **Read as "not yet", not "no".** Since the queue landed this is the
    /// drain gate as much as the entry gate — `submitPhoneReply` holds a
    /// prompt whose gate is shut, and `drainQueuedPhoneReplies` asks this
    /// same question every tick until it opens. The two gates that do NOT
    /// open on their own are pulled out ahead of it, in
    /// `blockingReasonForReply()`.
    ///
    /// The reason string is carried out on the 200 body as the second half
    /// of "Queued — …", where a phone that reads it can draw it. Note it is
    /// no longer *shown*: before the queue this string reached the user as a
    /// 409, and today's phone returns on a 200 without reading the body.
    ///
    /// Mirrors `keepAliveIneligibilityReason`'s shim-state checks —
    /// same busy-shim guard, in the same order — but carries none of the
    /// keep-alive's own gates: a reply has no interval, no quota ceiling, and
    /// no custom-endpoint carve-out to consult.
    private func ineligibilityReasonForReply() -> String? {
        if channelId == nil { return "no channelId (session not launched yet)" }
        if isWorking { return "session busy" }
        if phoneReplyInFlight { return "reply already in flight" }
        if joiningReplyIsDue { return "an earlier message is about to start its turn" }
        // Its turn has started, but `isWorking` waits for the model's first frame.
        if controlTurnReplyId != nil { return "an earlier message is being answered" }
        if keepAliveInFlight { return "keep-alive in flight" }
        if !pendingPermissionRequestIds.isEmpty { return "permission request outstanding" }
        if lastAssistantHadAskUserQuestion { return "session is awaiting a user answer" }
        return nil
    }

    /// Why a phone reply must be REFUSED outright rather than held, or nil
    /// when waiting would fix it. See `phoneReplyBlockingReason` for the rule;
    /// this half only reads the state.
    ///
    /// `process?.isRunning == true && !isIntentionalStop` is the liveness test
    /// `hasActiveSession` and `activeCount` already use — one spelling, for
    /// the reason `requestPhoneReply` no longer has its own copy of the gate.
    /// **Both terms are load-bearing**: `proc.terminate()` is asynchronous, so
    /// `isRunning` lingers true for a few ms after `stop()` returns, which is
    /// exactly the window `stop()`'s own discard is placed to cover. See
    /// `hasActiveSession`, which records the same measurement.
    private func blockingReasonForReply() -> (reason: String, code: PhoneReplyRefusal)? {
        Self.phoneReplyBlockingReason(
            shimIsLive: process?.isRunning == true && !isIntentionalStop,
            permissionOutstanding: !pendingPermissionRequestIds.isEmpty,
            awaitingAnswer: lastAssistantHadAskUserQuestion
        )
    }

    /// Which prompts get a 409 instead of a place in the queue.
    ///
    /// **The split is "does this gate clear on its own?"** Most gates in
    /// `ineligibilityReasonForReply()` open by themselves — a turn ends, a
    /// latch unlatches, a channel arrives — so holding a prompt behind one is
    /// a wait the user never has to know about. The three below do not, and
    /// the phone cannot say so on its own: it reads only the status code, and
    /// a queued prompt is a 200. Held here, a prompt is `ok` to the sender and
    /// then silent for as long as the condition lasts — the exact failure
    /// `DeliveryOutcome` was built to end, reintroduced by the queue that was
    /// meant to help.
    ///
    /// **`shimIsLive` is the one that cost a review round.** The first
    /// revision split on gate IDENTITY and not on shim LIVENESS, which misses
    /// that two self-clearing gates are permanent on a shim that will never
    /// run again: nothing clears `isWorking` except a live CLI's `result`
    /// frame, and nothing clears `channelId` at all — `resetActivityState`
    /// touches neither. So an SSH drop mid-turn (the case that file calls the
    /// normal one) leaves `isWorking` latched true on a dead shim that
    /// `session.shim` still points at, while the roster keeps publishing the
    /// pane and the phone keeps drawing it as working. Every reply typed at
    /// it queued, answered `ok`, and then died with the object — no `deinit`,
    /// no discard, **not one log line**. On `main` those same replies got a
    /// 409 and the words stayed in the composer.
    ///
    /// **What this does NOT cover is a wait that BEGINS later** — a prompt
    /// queued behind an ordinary turn stays queued if that turn ends by
    /// raising a hand. That one was accepted while the session was merely
    /// busy, which was true when it was said, and the question it now waits
    /// behind is on the same screen as the composer that sent it.
    ///
    /// The two human gates are "normally a human" rather than "only a human":
    /// `cancel_request` clears a pending permission and the `result` backstop
    /// drops an orphaned AskUserQuestion flag. Both are aborts, not answers,
    /// and neither is worth holding a prompt against.
    ///
    /// Pure and static so the probe can reach it — this is the branch that
    /// decides whether a user's words come back to them or vanish.
    nonisolated static func phoneReplyBlockingReason(shimIsLive: Bool,
                                                     permissionOutstanding: Bool,
                                                     awaitingAnswer: Bool) -> (reason: String, code: PhoneReplyRefusal)? {
        // First, because it is the only one of the three the user cannot fix
        // by looking at the Mac's screen.
        if !shimIsLive {
            // **States a fact and offers both moves, because three states
            // reach here and no single instruction fits them.** A shim that
            // crashed is auto-reconnecting for 3-21s and just needs another
            // send; one caught in the ~150ms between `session.shim = shim`
            // and `start()` has never run at all; one genuinely stopped does
            // need reopening. "Reopen it on the Mac" was the first wording
            // and it is wrong instruction in two of the three.
            return ("That session is not running on the Mac right now — try again shortly, or reopen it there", .dead)
        }
        if permissionOutstanding {
            return ("That session is waiting for a permission answer — answer it on the Mac first", .permissionPending)
        }
        if awaitingAnswer {
            return ("That session is waiting for an answer to its own question", .asking)
        }
        return nil
    }

    /// Whether a prompt submitted right now goes straight in, or joins the
    /// queue behind whatever is already waiting.
    ///
    /// **Pure, and static, so the probe can reach it.** This one expression
    /// is the rule the whole feature rests on, and the first version of this
    /// change left it inline in `submitPhoneReply` where nothing could pin
    /// it: deleting the `queueIsEmpty` term — which is FIFO precedence, the
    /// property whose loss makes a conversation a different conversation —
    /// left all seventeen queue assertions green. `keepAliveDisposition` is
    /// the precedent for lifting a decision out of the shim like this.
    nonisolated static func phoneReplyMayInjectNow(queueIsEmpty: Bool, gateReason: String?) -> Bool {
        queueIsEmpty && gateReason == nil
    }

    /// What the phone is told, given what the queue did with the prompt and
    /// what the gate says right now.
    ///
    /// **Pure because the three strings below are the ones the user reads**,
    /// and until this was lifted nothing could reach them. Measured on the
    /// revision that shipped the queue: swapping `.empty` to a `.queued` —
    /// which would put a blank turn in the transcript under a 200 — passed
    /// every assertion in the suite, as did rewording any of the three. The
    /// same lift had already been made twice in this feature for the same
    /// reason (`phoneReplyMayInjectNow`, `phoneReplyBlockingReason`); this is
    /// the third and last place it applies.
    ///
    /// `gateReason` is `ineligibilityReasonForReply()`'s answer. Its `nil`
    /// case is the one the whole queue exists for: the gate is open and the
    /// prompt is waiting anyway, because older ones are ahead of it.
    nonisolated static func phoneReplyDisposition(for result: PhoneReplyQueue.AppendResult,
                                                  gateReason: String?) -> PhoneReplyDisposition {
        switch result {
        case .empty:
            return .refused("The message was empty", code: .empty)
        case .full(let capacity):
            return .refused("Already \(capacity) messages waiting — let the session catch up", code: .queueFull)
        case .queued:
            // Reported as it stands NOW, and it can be stale by the time the
            // phone renders it — the turn may end a second later. That is the
            // honest shape anyway: it says why the prompt is waiting, not how
            // long it will wait. The reasons where saying "waiting" would be
            // a lie the user acts on never reach here at all;
            // `blockingReasonForReply()` refuses those before the queue.
            return .queued(reason: gateReason ?? "an earlier message is still waiting")
        }
    }

    /// The phone's entry point for a typed prompt: injects it if the shim
    /// can take one right now, and otherwise queues it.
    ///
    /// **The queue is why this is not just `requestPhoneReply`.** Every gate
    /// in `ineligibilityReasonForReply()` used to be a refusal the phone
    /// showed beside the user's own words, which made a prompt sent at a busy
    /// session something to retry by hand — a thing the Mac's composer never
    /// asks of anyone. The gates themselves are unchanged and still decide
    /// when an injection may happen; what changed is that a closed gate now
    /// means "later" rather than "no".
    ///
    /// Refuses only what waiting cannot fix: blank text, a queue already at
    /// `PhoneReplyQueue.capacity`, and the two gates that need a human —
    /// see `blockingReasonForReply()`.
    ///
    /// **A queue that is not empty takes precedence over an open gate.**
    /// Injecting a fresh prompt while older ones wait would deliver them out
    /// of the order they were typed, which for a conversation is not a
    /// reordering but a different conversation.
    ///
    /// `duringTurn` hands the text to a turn that is running, as the Mac's composer does, instead of
    /// queueing it. With no turn running it changes nothing.
    func submitPhoneReply(text: String, replyId: String? = nil, duringTurn: Bool = false) -> PhoneReplyDisposition {
        // Ahead of everything else, including the emptiness check: a session
        // waiting on a human must say so whether or not the text was blank,
        // because that is the one refusal the user can act on.
        if let blocking = blockingReasonForReply() {
            // **The reason, not a guess at it.** This line used to say
            // "needs an answer on the Mac" for all three, so the dead-shim
            // case — the one this whole change exists to make findable —
            // was recorded as a completely different cause, and it is the
            // first line anyone reading an SSH-drop log would hit.
            logger.notice("roster reply \(self.keepAliveLogLabel, privacy: .public): refused — \(blocking.reason, privacy: .public)")
            return .refused(blocking.reason, code: blocking.code)
        }
        if duringTurn, let replyId,
           Self.replyMayJoinTurn(turnInFlight: isWorking || phoneReplyInFlight || joiningReplyIsDue || controlTurnReplyId != nil,
                                 queueIsEmpty: queuedPhoneReplies.isEmpty,
                                 keepAliveInFlight: keepAliveInFlight),
           joinTurn(text: text, replyId: replyId) {
            return .joining
        }
        if Self.phoneReplyMayInjectNow(queueIsEmpty: queuedPhoneReplies.isEmpty,
                                       gateReason: ineligibilityReasonForReply()),
           requestPhoneReply(text: text, replyId: replyId) {
            return .injected
        }
        let appended = queuedPhoneReplies.append(text: text, replyId: replyId)
        let disposition = Self.phoneReplyDisposition(
            for: appended,
            gateReason: ineligibilityReasonForReply()
        )
        switch (appended, disposition) {
        case (.full(let capacity), _):
            logger.notice("roster reply \(self.keepAliveLogLabel, privacy: .public): queue full at \(capacity, privacy: .public)")
        case (.queued(let depth), .queued(let why)):
            logger.notice("roster reply \(self.keepAliveLogLabel, privacy: .public): queued at depth \(depth, privacy: .public) — \(why, privacy: .public)")
            scheduleQueuedPhoneReplyDrain()
        default:
            break
        }
        return disposition
    }

    /// Whether a `duringTurn` message goes straight to the CLI. Not past prompts that already wait, or
    /// the order changes; not into a keep-alive, whose frames never reach the user.
    nonisolated static func replyMayJoinTurn(turnInFlight: Bool, queueIsEmpty: Bool, keepAliveInFlight: Bool) -> Bool {
        turnInFlight && queueIsEmpty && !keepAliveInFlight
    }

    /// Hands `text` to the running turn. Sets no latch: the turn is already in flight, and the CLI
    /// queues what it cannot take yet. False when there is no channel or no text.
    private func joinTurn(text: String, replyId: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let channelId, !trimmed.isEmpty else { return false }
        let uuid = UUID().uuidString.lowercased()
        controlReplyIds.remove(replyId)
        joiningReplies.add(uuid: uuid, replyId: replyId)
        sendUserMessage(trimmed, uuid: uuid, channelId: channelId)
        logger.notice("control message \(self.keepAliveLogLabel, privacy: .public): handed to the running turn")
        return true
    }

    /// The envelope of a message typed by a person. Unlike a keep-alive, it is meant to be visible in
    /// the transcript and the replay.
    private func sendUserMessage(_ text: String, uuid: String, channelId: String) {
        sendToShim([
            "type": "webview_message",
            "message": [
                "type": "io_message",
                "channelId": channelId,
                "done": false,
                "message": [
                    "type": "user",
                    "session_id": "",
                    "origin": ["kind": "human"] as [String: Any],
                    "parent_tool_use_id": NSNull(),
                    "uuid": uuid,
                    "message": [
                        "role": "user",
                        "content": [["type": "text", "text": text]],
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ])
    }

    /// Injects `text` as a user turn if one can start right now. False changes nothing: the text is
    /// not queued, so the caller keeps it and tries again. `onStarted` runs once the CLI echoes the text
    /// or ends a turn; until then a later call is refused, so one CLI never gets the text twice.
    func submitIfIdle(text: String, onStarted: @escaping @MainActor () -> Void) -> Bool {
        guard awaitedStart == nil, liveChannelOpen, boundSession?.pendingInitialPrompt == nil,
              blockingReasonForReply() == nil,
              Self.phoneReplyMayInjectNow(queueIsEmpty: queuedPhoneReplies.isEmpty,
                                          gateReason: ineligibilityReasonForReply()) else { return false }
        guard requestPhoneReply(text: text) else { return false }
        awaitedStart = (text.trimmingCharacters(in: .whitespacesAndNewlines), onStarted)
        return true
    }

    /// Injects a reply typed on the phone, or a job wake, as a real user turn.
    ///
    /// Reuses `requestKeepAlive`'s busy-shim guard — never its swallow
    /// latches. A keep-alive hides itself on purpose; a reply is the
    /// opposite and must appear in the transcript and the replay exactly as
    /// if it had been typed at this Mac, or the user cannot see what they
    /// told the session to do. It carries its own re-entrancy latch,
    /// `phoneReplyInFlight` — see that property's doc for why `isWorking`
    /// cannot do this job alone.
    ///
    /// **Private: callers must check the queue first.** A caller that
    /// reached this directly would skip the queue, and skipping the queue
    /// means overtaking prompts the same user typed earlier.
    ///
    /// Returns whether it was injected. `submitPhoneReply` turns a false
    /// into a wait unless the text was blank; `drainQueuedPhoneReplies`
    /// turns one into a logged drop.
    ///
    /// **The gate is read from `ineligibilityReasonForReply()`, not spelled
    /// again here.** It used to be a second hand-written copy of the same
    /// six conditions, and the two agreeing was the only thing keeping the
    /// drain's drop branch unreachable — so one condition added to either
    /// list would have turned a review-visible duplication into words the
    /// user was told had been sent, gone, with an error line that cannot
    /// name them (the text is never logged, correctly). A guard nobody has
    /// to keep in sync cannot drift.
    @discardableResult
    private func requestPhoneReply(text: String, replyId: String? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let why = ineligibilityReasonForReply() {
            logger.notice("roster reply refused: \(why, privacy: .public)")
            return false
        }
        // Unreachable as a refusal — `ineligibilityReasonForReply()` tests
        // `channelId == nil` as its first branch, and nothing suspends between
        // the two — but the unwrap itself is required by the envelope below.
        guard let channelId else {
            logger.notice("roster reply refused: no channelId")
            return false
        }
        phoneReplyInFlight = true
        // Remembered BEFORE the injection goes out: the echo can arrive on
        // the very next frame, and a pair recorded afterwards would miss it.
        pendingPhoneReply = replyId.map { (id: $0, text: trimmed) }
        if let replyId, controlReplyIds.contains(replyId) {
            controlTurnReplyId = replyId
            controlReplyIds.remove(replyId)
        }
        sendUserMessage(trimmed, uuid: UUID().uuidString.lowercased(), channelId: channelId)
        logger.notice("roster reply \(self.keepAliveLogLabel, privacy: .public): injected")

        phoneReplyTimeout?.cancel()
        phoneReplyGeneration &+= 1
        let generation = phoneReplyGeneration
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.phoneReplyInFlight, self.phoneReplyGeneration == generation else { return }
            self.endPhoneReplyFlight()
            // Injection never reached the CLI, so nothing will clear this.
            self.controlTurnReplyId = nil
            // Error, not notice: a latched reply refuses every later reply
            // from this shim silently — the phone gets no indication why.
            logger.error("roster reply \(self.keepAliveLogLabel, privacy: .public): no CLI activity after \(Self.phoneReplyTimeoutSeconds)s — unlatched")
        }
        phoneReplyTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.phoneReplyTimeoutSeconds, execute: timeout)
        return true
    }

    /// The phone's own id for the reply most recently injected, paired with
    /// the exact text, so the CLI's echo of that text can be streamed back
    /// under the id the phone already stored it as. See `SessionEvent.events`'
    /// `stampUser`. Overwritten by the next reply; cleared once matched, so a
    /// later identical prompt typed on the Mac is not mistaken for it.
    private var pendingPhoneReply: (id: String, text: String)?
    /// Reply ids `send_message` registered before `submitPhoneReply`. The
    /// drain calls `requestPhoneReply` directly, so the stamp has to live
    /// there rather than only on the immediate `.injected` return.
    private var controlReplyIds: Set<String> = []
    /// The control reply whose turn is in flight. `pendingPhoneReply` is
    /// cleared when the echo matches, long before the turn ends.
    private var controlTurnReplyId: String?
    /// Messages handed to a running turn, by the uuid the CLI echoes.
    private var joiningReplies = JoiningReplies()
    private var turnEndedAt = Date.distantPast
    private var joiningReplyIsDue: Bool { joiningReplies.isDue(turnEndedAt: turnEndedAt, now: Date()) }

    func noteControlReply(_ id: String) { controlReplyIds.insert(id) }
    func forgetControlReply(_ id: String) { controlReplyIds.remove(id) }

    /// What `session_status` / `latest_reply` / `wait_turn` read. `state` is
    /// `asking` while a question is up, else `working` while a turn is in
    /// flight, else `idle`. `turnDone` is the control turn whose `result`
    /// already landed; an in-flight id reports `turnDone: false` and no text,
    /// so a previous answer is not mistaken for this one.
    nonisolated struct ControlTurnSnapshot: Equatable, Sendable {
        var state: String
        var replyId: String?
        var text: String?
        var turnDone: Bool
    }

    private var latestReplyText: String?
    private var controlFinishedReplyId: String?
    private var controlFinishedTexts: [String: String] = [:]
    private var controlFinishedOrder: [String] = []

    /// Which control turn a status query reports. Nil: `replyId` names no turn this shim knows (never sent, dropped, or forgotten).
    nonisolated static func controlTurnSnapshot(state: String, replyId: String?, inFlight: String?, queued: Set<String>,
                                                finishedId: String?, finished: [String: String], latestText: String?) -> ControlTurnSnapshot? {
        if let replyId {
            if replyId == inFlight {
                return ControlTurnSnapshot(state: state, replyId: replyId, text: nil, turnDone: false)
            }
            if queued.contains(replyId) {
                return ControlTurnSnapshot(state: state, replyId: replyId, text: nil, turnDone: false)
            }
            if let text = finished[replyId] {
                return ControlTurnSnapshot(state: state, replyId: replyId, text: text, turnDone: true)
            }
            return nil
        }
        if let inFlight {
            return ControlTurnSnapshot(state: state, replyId: inFlight, text: nil, turnDone: false)
        }
        if !queued.isEmpty {
            return ControlTurnSnapshot(state: state, replyId: nil, text: nil, turnDone: false)
        }
        if let finishedId, let text = finished[finishedId] {
            return ControlTurnSnapshot(state: state, replyId: finishedId, text: text, turnDone: true)
        }
        return ControlTurnSnapshot(state: state, replyId: nil, text: latestText, turnDone: false)
    }

    /// `state` for the status verbs. A question outranks a permission prompt because an AskUserQuestion is itself one.
    nonisolated static func controlState(askingQuestion: Bool, permissionPending: Bool, working: Bool) -> String {
        if askingQuestion { return "asking" }
        if permissionPending { return "permission" }
        return working ? "working" : "idle"
    }

    /// The `state` the turn verbs (`session_status`, `latest_reply`, `wait_turn`) and `listen` events report.
    var controlStateWire: String {
        Self.controlState(
            askingQuestion: lastAssistantHadAskUserQuestion || !pendingAskUserQuestionRequestIds.isEmpty,
            permissionPending: !pendingPermissionRequestIds.subtracting(pendingAskUserQuestionRequestIds).isEmpty,
            working: isWorking)
    }

    func controlTurnSnapshot(replyId: String?) -> ControlTurnSnapshot? {
        let state = controlStateWire
        // The first-turn id lives on the session, so a shim rebuilt before sending it still reports it queued.
        var queued = controlReplyIds
        if let firstTurn = boundSession?.pendingInitialPromptReplyId { queued.insert(firstTurn) }
        queued.formUnion(joiningReplies.replyIds)
        return Self.controlTurnSnapshot(state: state, replyId: replyId, inFlight: controlTurnReplyId,
                                        queued: queued, finishedId: controlFinishedReplyId,
                                        finished: controlFinishedTexts, latestText: latestReplyText)
    }

    /// Tear down the flight's state in one place, so no path can clear the
    /// latch and leave the watchdog behind.
    private func endPhoneReplyFlight() {
        phoneReplyInFlight = false
        phoneReplyTimeout?.cancel()
        phoneReplyTimeout = nil
        // **The echo cannot arrive after the flight ends**, so a pair still
        // sitting here is one whose echo never came — the watchdog fired, the
        // shim died, or the CLI reshaped the frame. Left in place it stamps
        // the NEXT identical prompt typed on the Mac with the phone's id, and
        // the phone then drops that genuine turn as a duplicate of its own
        // old sent record. Found by review; the field's own doc claimed this
        // was already true.
        pendingPhoneReply = nil
    }

    // MARK: - Phone reply queue

    /// Machine-readable refusal, so a caller can decide whether retrying helps.
    enum PhoneReplyRefusal: String, Equatable, Sendable {
        case dead
        case permissionPending = "permission_pending"
        case asking
        case queueFull = "queue_full"
        case empty
    }

    /// What became of a prompt the phone submitted. Returned rather than a
    /// `Bool` because `queued` is a success the phone must be able to tell
    /// from `injected` — same 200, different thing to say about it.
    enum PhoneReplyDisposition: Equatable {
        case injected
        /// Handed to the turn that is running (`duringTurn`). The CLI decides when it is read.
        case joining
        /// Held. `reason` is the gate that was closed — or, when the gate is
        /// open and the queue merely is not empty, that there are older
        /// prompts ahead of this one.
        ///
        /// **Carries no position.** The first version passed the depth
        /// through here and `CanopyApp` dropped it on the floor, because
        /// `DeliveryOutcome` has nowhere to put it; a phone that wants to
        /// draw "3rd in line" needs a change on this side either way, and
        /// that is the change to add it back in.
        case queued(reason: String)
        /// Waiting would not help — blank text, a full queue, or one of the
        /// three in `phoneReplyBlockingReason`.
        case refused(String, code: PhoneReplyRefusal)
    }

    /// Prompts waiting for a shim that can take one. See `PhoneReplyQueue`
    /// for the ordering rules; this file owns when they are allowed to move.
    private var queuedPhoneReplies = PhoneReplyQueue()

    /// The pending drain check, or nil when none is scheduled.
    private var phoneReplyQueueTick: DispatchWorkItem?

    /// Monotonic tick id, same purpose and same discipline as
    /// `phoneReplyGeneration`: `DispatchWorkItem.cancel()` cannot interrupt an
    /// item already dequeued, and a stale tick that ran anyway would clear
    /// `phoneReplyQueueTick` while it points at a LIVE successor — leaving
    /// that successor scheduled but unregistered, so the next arm sees nil
    /// and adds a second one. Not a spiral (each tick arms at most one), but
    /// the poll rate doubles for the life of the queue, which is the kind of
    /// thing nobody would ever look for.
    private var phoneReplyQueueGeneration = 0

    /// How often to re-test the gate while something is waiting.
    ///
    /// **A poll rather than a hook on each gate, deliberately.** The gates
    /// clear from more places than anyone will keep listed — `isWorking`
    /// going false, the `result` backstop, a keep-alive unlatching,
    /// the reply watchdog unlatching, `channelId` arriving, a permission
    /// decision applying or being cancelled, an AskUserQuestion being
    /// answered — and a queue drained only from the sites someone
    /// remembered to wire would fail by
    /// holding a user's words forever, silently, on whichever path was
    /// missed. One tick that asks the same question the injector asks cannot
    /// miss a path, and it runs only while the queue is non-empty, which is
    /// almost never. Half a second is invisible against a turn.
    private static let phoneReplyQueueTickSeconds: TimeInterval = 0.5

    /// Arms the next drain check, unless one is already armed or there is
    /// nothing waiting.
    private func scheduleQueuedPhoneReplyDrain() {
        guard phoneReplyQueueTick == nil, !queuedPhoneReplies.isEmpty else { return }
        phoneReplyQueueGeneration &+= 1
        let generation = phoneReplyQueueGeneration
        let tick = DispatchWorkItem { [weak self] in
            guard let self, self.phoneReplyQueueGeneration == generation else { return }
            self.phoneReplyQueueTick = nil
            self.drainQueuedPhoneReplies()
        }
        phoneReplyQueueTick = tick
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.phoneReplyQueueTickSeconds, execute: tick)
    }

    /// Injects the oldest waiting prompt if the shim can take one, then arms
    /// the next check for whatever is left.
    ///
    /// **One per tick, and that is the serialisation.** `requestPhoneReply`
    /// sets `phoneReplyInFlight` as it injects, so the next tick's gate is
    /// closed until that turn is under way — the queue drains at the speed
    /// the session finishes turns, which is the only speed it could drain at
    /// without stacking two user turns into one.
    private func drainQueuedPhoneReplies() {
        guard !queuedPhoneReplies.isEmpty else { return }
        if ineligibilityReasonForReply() == nil, let next = queuedPhoneReplies.takeNext() {
            if !requestPhoneReply(text: next.text, replyId: next.replyId) {
                // The gate said yes and the injector said no, so something
                // cleared between two statements on the same run loop —
                // nothing does that today. Dropped rather than put back:
                // re-queuing a prompt the injector keeps rejecting spins this
                // tick forever, and the log line is what makes the loss
                // findable. Error, not notice: the phone was told `ok`.
                if let replyId = next.replyId { controlReplyIds.remove(replyId) }
                logger.error("roster reply \(self.keepAliveLogLabel, privacy: .public): queued prompt refused at injection — dropped")
            }
        }
        scheduleQueuedPhoneReplyDrain()
    }

    /// Drops every waiting prompt on every live shim.
    ///
    /// **For quit, which reaches no shim's own teardown.**
    /// `applicationWillTerminate` does not call `stop()` on a live owned shim
    /// — its own comment says so, and `stopOrphanedSessions()` skips owned
    /// shims by construction — so before this the queue died at quit with no
    /// line at all, which is the one thing the whole design leans on. A
    /// `deinit` cannot stand in: deinits do not run at process exit.
    ///
    /// Nothing is recoverable here and nothing is meant to be. The app is
    /// going away; what this buys is the count in the log, so "I sent that
    /// and it never arrived" has an answer tomorrow.
    @MainActor static func discardAllQueuedPhoneReplies() {
        for shim in instances.allObjects {
            shim.discardQueuedPhoneReplies()
        }
    }

    /// Drops every waiting prompt. Reached from `resetActivityState` — the
    /// shim died, is reconnecting, or exited on purpose — and from `stop()`,
    /// which does not go through that function at all. Idempotent, which is
    /// what lets both call it.
    ///
    /// **The trade, stated so nobody has to re-derive it.** These prompts
    /// were acknowledged to the phone, so dropping them loses words the user
    /// believes were sent, and the log line is the only trace. Keeping them
    /// costs more: the same reasoning that makes `endPhoneReplyFlight` clear
    /// its latch here applies — the shim they were addressed to is gone, and
    /// a prompt injected into whatever comes back, minutes later and out of
    /// the context that produced it, is words put into a conversation the
    /// user is no longer having. An SSH reconnect is the common case and it
    /// takes the same rule; that is a known cost, not an oversight.
    private func discardQueuedPhoneReplies() {
        phoneReplyQueueTick?.cancel()
        phoneReplyQueueTick = nil
        // Retires any tick already dequeued, which `cancel()` cannot reach.
        phoneReplyQueueGeneration &+= 1
        let dropped = queuedPhoneReplies.removeAll()
        controlReplyIds.removeAll()
        guard dropped > 0 else { return }
        logger.error("roster reply \(self.keepAliveLogLabel, privacy: .public): dropped \(dropped, privacy: .public) queued prompt(s) — the shim is gone")
    }

    /// The verbatim text the CC extension's own Deny button sends, captured
    /// 2026-09-04 from a real click —
    /// `docs/superpowers/specs/2026-09-04-permission-response-capture.md`.
    /// The model receives this as the tool result; it is what makes the
    /// model stop and explain rather than silently retry. Not decoration —
    /// do not reword it.
    private static let permissionDenyMessage =
        "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed."

    /// Answers an outstanding permission request from the phone.
    ///
    /// NOT a user turn. It takes no busy-shim guard, sets no reply latch,
    /// and writes nothing to the transcript — it answers a request the CLI
    /// is already blocked on, not a conversation turn. Routing is by
    /// `requestId`, which is per process: a decision for an id no longer in
    /// `pendingPermissionRequestIds` is dropped and logged, never applied to
    /// whatever is outstanding NOW, because that would approve a tool the
    /// user never saw. (`RosterReply.decisionTarget` has already picked the
    /// SESSION by the time this runs; this is the second, narrower check —
    /// the one request id — that only this shim's own pending set can
    /// answer.)
    ///
    /// Builds the exact envelope
    /// `docs/superpowers/specs/2026-09-04-permission-response-capture.md`
    /// captured from the real webview's Allow/Deny buttons — outer
    /// `type: "response"`, decision at `response.result.behavior` — and
    /// feeds it through `trackPermissionResponse`, the same function a real
    /// click's `userContentController` callback runs, so the pending id,
    /// the AskUserQuestion flag, and the raised-hand icon all clear exactly
    /// as they would for a click at this Mac. Then forwards it to the shim
    /// the same way `userContentController` forwards every webview→host
    /// message it doesn't special-case.
    ///
    /// Returns whether it was applied. **Every refusal below logs its own
    /// reason**, so the roster caller discards this rather than printing a
    /// second, less specific line for something already on the record. The
    /// value stays `@discardableResult` for the probe and for any future
    /// caller that wants to branch rather than log.
    @discardableResult
    /// The form a phone needs to answer an `AskUserQuestion`, or nil when the
    /// input is not one. A thin seam onto `AskUserQuestionForm` so the call
    /// site reads in this file's own vocabulary.
    static func askChoices(from inputs: Any?) -> [[String: Any]]? {
        AskUserQuestionForm.choices(from: inputs)
    }

    func applyPermissionDecision(requestId: String, decision: String,
                                 answers: [String: String]? = nil) -> Bool {
        // An AskUserQuestion's `inputs` is the QUESTION, not an answer, so
        // echoing it back unchanged as `updatedInput` resolves the request
        // with the prompt itself and the tool never receives what it asked
        // for. Worse, the `cancel_request` below would then hide the real
        // prompt on the Mac, leaving nowhere to answer it.
        //
        // **So the refusal is about a MISSING answer, not about the tool.**
        // It used to be unconditional, which is what left the phone rendering
        // these as raw JSON with nothing to press. A phone that sends the
        // picked labels supplies exactly what the extension's own form writes
        // into `answers`, and the request resolves the way it does at the Mac.
        // `merged` is strict about which labels it will accept — see its doc.
        var answeredInput: Any?
        if pendingAskUserQuestionRequestIds.contains(requestId) {
            guard decision == "allow" else {
                logger.notice("roster decision refused: requestId \(requestId, privacy: .public) is an AskUserQuestion, which is answered by picking an option, not by \(decision, privacy: .public)")
                return false
            }
            guard let answers, !answers.isEmpty,
                  let merged = AskUserQuestionForm.merged(
                      inputs: pendingPermissionRequestInputs[requestId], answers: answers)
            else {
                logger.notice("roster decision refused: requestId \(requestId, privacy: .public) is an AskUserQuestion and the answer did not resolve it")
                return false
            }
            answeredInput = merged
        }
        guard pendingPermissionRequestIds.contains(requestId) else {
            logger.notice("roster decision refused: requestId \(requestId, privacy: .public) not outstanding on this shim")
            return false
        }
        let result: [String: Any]
        switch decision {
        case "allow", "allowAlways":
            let updatedInput: Any = answeredInput
                ?? pendingPermissionRequestInputs[requestId]
                ?? [String: Any]()
            // "Always" is not a third behavior — it is `allow` carrying the
            // CLI's proposed rules, which is exactly what the extension's own
            // button sends. An empty proposal degrades to a plain allow and
            // says so in the log; the phone is not supposed to offer the
            // choice in that case (`allowAlways` in the push tells it so), and
            // a decision arriving anyway must not silently claim to have
            // written a rule it had none for.
            let rules = decision == "allowAlways"
                ? (pendingPermissionRequestSuggestions[requestId] ?? [])
                : []
            if decision == "allowAlways", rules.isEmpty {
                logger.notice("roster decision allowAlways: no rules proposed for requestId \(requestId, privacy: .public); applying a plain allow")
            }
            result = [
                "behavior": "allow",
                "updatedPermissions": rules,
                "updatedInput": updatedInput,
            ]
        case "deny":
            result = [
                "behavior": "deny",
                "interrupt": true,
                "message": Self.permissionDenyMessage,
            ]
        default:
            logger.notice("roster decision refused: unrecognized decision \(decision, privacy: .public) for requestId \(requestId, privacy: .public)")
            return false
        }
        let response: [String: Any] = [
            "type": "response",
            "requestId": requestId,
            "response": [
                "type": "tool_permission_response",
                "result": result,
            ] as [String: Any],
        ]
        trackPermissionResponse(response)
        sendToShim(["type": "webview_message", "message": response])
        // Take the prompt off the Mac's screen. The extension resolves the
        // request and the tool runs, but nothing tells the WEBVIEW that its
        // own dialog is spent — measured on device 2026-09-04: a phone Allow
        // dispatched the Bash tool at once (`tool_dispatch_start`,
        // `permissionDecisionMs=143442`) while the Allow/Deny buttons stayed
        // on screen, so the round trip read as "nothing happened". The user
        // then pressed the stale Deny, and a second, contradicting response
        // for the same requestId went in behind a tool that had already run.
        // `cancel_request` is the extension's own verb for retracting a
        // prompt (see `trackPermissionState`), so the webview already knows
        // how to hide on it and no new UI contract is invented here.
        sendToWebView([
            "type": "cancel_request",
            "targetRequestId": requestId,
        ] as [String: Any])
        // The approved tool is only now about to run, but the pending id is
        // already gone and `isWorking` is still false — so without this stamp
        // the next `KeepAliveCoordinator` tick passes every gate and injects a
        // refresh prompt into the middle of the turn this decision just
        // resumed. A remote decision reaches that window in its NORMAL case:
        // the session has been idle long enough to qualify precisely because
        // the user was away, which is why they answered from the phone.
        keepAliveGate.noteActivity(at: Date())
        logger.notice("roster decision \(decision, privacy: .public): applied to requestId \(requestId, privacy: .public)")
        return true
    }

    /// Tear down the flight's state in one place, so no path can clear the
    /// latch and leave the watchdog or the evidence flags behind.
    private func endKeepAliveFlight() {
        keepAliveInFlight = false
        keepAliveEchoSeen = false
        keepAliveTimeout?.cancel()
        keepAliveTimeout = nil
    }

    /// True when a `user` io_message carries our injected refresh prompt.
    ///
    /// Whole-text equality, never `contains`, for the reason `isRecapEcho`
    /// gives: a substring match would treat as ours any message that merely
    /// quotes the prompt — pasting a transcript excerpt, or filing a bug
    /// about this very feature.
    ///
    /// Pure and static so `_SidebarLogicProbe` can exercise the shapes
    /// without a live shim.
    static func isKeepAliveEcho(_ ioMsg: [String: Any]) -> Bool {
        guard let msg = ioMsg["message"] as? [String: Any] else { return false }
        let text: String
        if let content = msg["content"] as? [[String: Any]] {
            text = content
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
        } else if let content = msg["content"] as? String {
            text = content
        } else {
            return false
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == KeepAliveGate.promptText
    }

    /// What `consumeKeepAliveTraffic` should do with one message.
    ///
    /// Exists so the swallow — the part of this feature that hides a turn
    /// from Canopy's own trackers, and the part whose one shipped bug was a
    /// wrong swallow — is decidable by a pure function the probe can reach.
    /// The earlier claim that it could not be was wrong: the decision reads
    /// the message and two Bools and nothing else, which is exactly the
    /// shape `strippingReplayArtifacts` already has. Reverting the
    /// `system/init` swallow used to leave the whole suite green; it is now
    /// one red assertion.
    ///
    /// "Swallow" here means **skip the trackers**. Every swallowed frame is
    /// still forwarded to the webview — see `consumeKeepAliveTraffic` for why
    /// that changed and what hides the turn on screen instead.
    enum KeepAliveDisposition: Equatable {
        /// Not ours, or nothing in flight. The message continues down the
        /// pipeline untouched.
        case passThrough
        /// Skip the trackers, changing no state.
        case swallow
        /// Skip the trackers, and record that the CLI has acknowledged our
        /// injection.
        case swallowMarkingEcho
        /// Skip the trackers and end the flight. `refreshed` is false when
        /// the turn reported an error, which is NOT a refresh — see the
        /// enum's use in `consumeKeepAliveTraffic`.
        case completeFlight(refreshed: Bool)
        /// End the flight but let the message through: a `result` arrived
        /// without our echo, so the turn was somebody else's.
        case abandonFlightPassingThrough
    }

    /// True when a CLI `result` frame reports failure rather than success.
    ///
    /// Both spellings are checked because the CLI uses both and neither is
    /// documented: `is_error: true` on the frame, and a `subtype` other than
    /// `"success"` (a live capture of a healthy refresh shows
    /// `result/success`, so the field is present and meaningful). An
    /// unrecognised shape is read as success, matching the rest of this file's
    /// treatment of unknown frames — the alternative would turn a protocol
    /// change into a permanently declining keep-alive.
    static func keepAliveResultFailed(_ ioMsg: [String: Any]) -> Bool {
        if ioMsg["is_error"] as? Bool == true { return true }
        if let subtype = ioMsg["subtype"] as? String, subtype != "success" { return true }
        return false
    }

    /// Classify one message against a flight's state. Pure; see
    /// `KeepAliveDisposition`.
    static func keepAliveDisposition(
        _ message: [String: Any],
        inFlight: Bool,
        echoSeen: Bool
    ) -> KeepAliveDisposition {
        guard inFlight else { return .passThrough }

        // Unsolicited extension→webview messages are wrapped, responses are
        // not. Accept both so a protocol tweak degrades to "the trackers
        // count our turn" rather than "latched forever".
        let nested: [String: Any]
        if message["type"] as? String == "from-extension",
           let inner = message["message"] as? [String: Any]
        {
            nested = inner
        } else {
            nested = message
        }
        guard nested["type"] as? String == "io_message",
              let ioMsg = nested["message"] as? [String: Any]
        else { return .passThrough }

        switch ioMsg["type"] as? String {
        case "command_lifecycle":
            // Emitted twice at the start of the turn. Ours, so the trackers
            // must not see it; the webview gets it anyway and renders
            // nothing for it that the hide script does not cover (measured
            // on 2.1.268 — no chip appeared).
            return .swallow

        case "system" where ioMsg["subtype"] as? String == "init":
            // **The stuck-spinner bug, measured rather than reasoned.** An
            // ordinary turn re-emits `system/init`, which this code first
            // shipped without swallowing on the argument that only a FORK
            // announces itself that way and a keep-alive does not fork.
            // That argument is wrong: a `[keepalive-traffic]` capture shows
            // `command_lifecycle` twice, then `system/init`, then
            // `system/status`, all BEFORE the echo. The webview treats any
            // init as "a turn just started" and only a `result` clears it —
            // which at the time was DROPPED — so the pane spun forever with
            // no error and no recovery.
            //
            // Since the swallow stopped dropping frames from the webview,
            // init and result both reach it and the busy flag clears on its
            // own — measured on 2.1.268, with the pane idle. The disposition
            // is still `.swallow` because the trackers must not see an init
            // for a turn the user did not start.
            //
            // `system/status` is deliberately NOT swallowed. It rides the
            // same burst, but it carries the permission-mode UI state
            // (`launch_claude` injects a synthetic one for exactly that),
            // and it is not what sets busy — the spinner cleared once init
            // alone was swallowed, measured. Dropping it would risk a stale
            // mode indicator to fix a bug it was not causing.
            return .swallow

        case "user":
            // The extension echoes the submitted prompt back. Ours is the
            // one frame the trackers must never count as a user turn.
            // Matched on content, so a genuine prompt racing the refresh
            // still counts.
            return Self.isKeepAliveEcho(ioMsg) ? .swallowMarkingEcho : .passThrough

        case "assistant", "stream_event":
            // Only after the echo. Before it, a turn on the wire cannot be
            // ours — the CLI has not acknowledged our injection yet — and
            // swallowing it would hide somebody else's reply from the
            // trackers. A background subagent's frames are never the refresh's.
            guard isMainConversationMessage(ioMsg) else { return .passThrough }
            return echoSeen ? .swallow : .passThrough

        case "result":
            // Positive evidence only, because of this shape of failure:
            // claiming the first `result` unconditionally eats the next REAL
            // turn's when our injection was dropped. The webview still gets
            // that `result` now, so its busy flag clears; what sticks is the
            // trackers' view — `isWorking` never falls, so the dot and the pad
            // breathe "working" forever, every gate reports "session busy", and
            // no completion notification fires.
            guard echoSeen else { return .abandonFlightPassingThrough }
            return .completeFlight(refreshed: !Self.keepAliveResultFailed(ioMsg))

        default:
            // Everything else passes through, notably `rate_limit_event`.
            return .passThrough
        }
    }

    /// Reshape one of our refresh's frames so the extension's cache
    /// countdown sees it and its transcript does not. Nil means drop.
    ///
    /// The echo is stamped `isSynthetic: true` — the extension then renders
    /// no bubble and keeps it out of the composer's ↑ history. `stream_event`s
    /// are dropped so no streaming row opens. The `assistant` frame keeps its
    /// `usage`, which is what the countdown reads, with `content` emptied so
    /// nothing renders. Everything else passes as is. Measured on 2.1.268:
    /// countdown 60m after the refresh, nothing on screen, ↑ recalls the
    /// user's own last prompt. An earlier revision forwarded the frames
    /// unchanged and hid the rendered turn with injected JS; that broke two
    /// ways (a stale hide attribute on a re-used DOM node hid a real turn,
    /// and the echo entered ↑ history), which is why the reshaping is done
    /// here, on the wire.
    static func keepAliveFrameForWebView(_ message: [String: Any]) -> [String: Any]? {
        guard message["type"] as? String == "from-extension",
              var nested = message["message"] as? [String: Any],
              nested["type"] as? String == "io_message",
              var ioMsg = nested["message"] as? [String: Any]
        else { return message }
        switch ioMsg["type"] as? String {
        case "user" where isKeepAliveEcho(ioMsg):
            ioMsg["isSynthetic"] = true
        case "stream_event":
            return nil
        case "assistant":
            guard var msg = ioMsg["message"] as? [String: Any] else { return message }
            msg["content"] = [Any]()
            ioMsg["message"] = msg
        default:
            return message
        }
        nested["message"] = ioMsg
        var out = message
        out["message"] = nested
        return out
    }

    /// Classify the CLI traffic generated by our own refresh injection.
    /// Returns true when the message is ours and must skip every tracker;
    /// the caller still forwards it to the webview.
    ///
    /// **Why the trackers never see it.** The pipeline has a later slot
    /// (`isCanopyOwnedResponse`) that hides a message from the webview while
    /// letting the trackers see it, and using it here looks strictly better —
    /// the `result` carries real usage the context meter wants. It is wrong for
    /// three separate reasons, each of which fires overnight on a machine
    /// nobody is at. `trackWorkingState` would flip `isWorking`, so every
    /// pane's sidebar dot and MacroPad key would breathe "working" once an hour
    /// all night. Its `result` branch calls `postTaskCompletedNotification()`,
    /// so each refresh would raise a user notification. And a turn finishing is
    /// what marks a session unread, so by morning the pad would be lit green
    /// across every pane with nothing behind it. What that costs instead is one
    /// tick of context-meter staleness — the meter misses the ~40 tokens the
    /// refresh itself added, until the next real turn's `result` supersedes it.
    /// `rate_limit_event` is a separate io_message type and falls through the
    /// `default` branch, so quota data still lands.
    ///
    /// **Why the webview DOES see it** (since PR #216; before that the
    /// frames were dropped outright). Extension 2.1.268's composer shows a
    /// prompt-cache countdown computed inside the webview from the
    /// `assistant` frames it receives, so a refresh it never saw did not
    /// move it: measured, 56m forty seconds after a refresh, and an hour
    /// after the user's own last turn it would read "Prompt cache likely
    /// expired" over a cache Canopy had just re-armed. Forwarded, the
    /// countdown reads 60m and the busy flag clears on its own once
    /// `result` arrives. `keepAliveFrameForWebView` reshapes the frames so
    /// nothing renders. Replay (`strippingKeepAliveArtifacts`) is unchanged,
    /// so after a reload the countdown runs from the last real turn — a
    /// conservative display, not a wrong one. What a failed refresh's
    /// `result` looks like on screen is unmeasured.
    ///
    /// A no-op unless a refresh is actually in flight.
    private func consumeKeepAliveTraffic(_ message: [String: Any]) -> Bool {
        guard keepAliveInFlight else { return false }

        // Every message crossing the wire during a refresh is worth a log line:
        // the swallow list is derived from what the extension actually emits,
        // and that set is documented nowhere. When it drifts, this is the only
        // record of what reached the trackers. `notice`, not `info`: this
        // subsystem's failure mode is silence at 3am, and `info` lives only in
        // a ring buffer that has rolled over long before anyone asks. Bounded
        // at a handful of lines per flight, once an interval. Unwrap exactly as
        // `keepAliveDisposition` does. This log is the discovery signal for the
        // extension's emissions drifting, so reading only the wrapped shape
        // would leave it blind to the one case it was added for.
        //
        // `stream_event` is skipped, and the earlier "bounded at a handful
        // of lines per flight" claim was wrong without it: deltas arrive one
        // per token, and these are `notice`, which is archived to disk. That
        // bound rested on the model obeying "do not use any tool and do not
        // think about this" — a request, not a constraint, and this project
        // has measured that a counter-instruction in a user turn does not
        // beat a system-prompt persona. A chatty session would have written
        // hundreds of archived lines per flight, per pane, every hour, all
        // night. The `assistant` line implies the stream arrived.
        let nested: [String: Any]
        if message["type"] as? String == "from-extension",
           let inner = message["message"] as? [String: Any]
        {
            nested = inner
        } else {
            nested = message
        }
        if let ioMsg = nested["message"] as? [String: Any],
           ioMsg["type"] as? String != "stream_event"
        {
            let ioType = (ioMsg["type"] as? String) ?? "?"
            let subtype = (ioMsg["subtype"] as? String).map { "/\($0)" } ?? ""
            logger.notice("[keepalive-traffic] \(self.keepAliveLogLabel, privacy: .public) \(ioType, privacy: .public)\(subtype, privacy: .public) echoSeen=\(self.keepAliveEchoSeen, privacy: .public)")
        }

        switch Self.keepAliveDisposition(message, inFlight: keepAliveInFlight, echoSeen: keepAliveEchoSeen) {
        case .passThrough:
            return false

        case .swallow:
            return true

        case .swallowMarkingEcho:
            keepAliveEchoSeen = true
            return true

        case .abandonFlightPassingThrough:
            logger.error("keep-alive \(self.keepAliveLogLabel, privacy: .public): result arrived with no echo — passing through, refresh lost")
            endKeepAliveFlight()
            return false

        case .completeFlight(let refreshed):
            endKeepAliveFlight()
            guard refreshed else {
                // **A failed turn is not a refresh, and it is deliberately
                // NOT retried early.** Rolling the injection's stamp back so
                // the next tick could retry was tried and REMOVED: nothing
                // else holds the session back — the latch is cleared, and
                // `isWorking` never rose because every keep-alive frame
                // skips `trackWorkingState` — so a rolled-back
                // failure made the session eligible again on the very next
                // tick, 60 seconds later. Against a persistent failure (a
                // standing 429, expired auth, a wedged CLI) that is one real
                // injected turn per minute all night: hundreds of API calls
                // and hundreds of permanent JSONL records, which is this
                // feature's own cost argument inverted far harder than
                // anything it guards against.
                //
                // Stacking a back-off on top of the rollback would work and
                // is deliberately not what this does, because two guards
                // covering each other is how a fix grows a fix. The stamp
                // stays where the injection put it, so a failed refresh
                // costs exactly one interval of delay — the same cost as not
                // having this feature for that one window — and the `.error`
                // line below is what makes it visible.
                //
                // Note the retry is unbounded on purpose for now: a failure
                // counter with a back-off is new behaviour whose wrong state
                // is easy to name (a transient 429 during a blip would
                // disable the feature for the rest of the night, after the
                // quota came back), so it is proposed rather than applied.
                logger.error("keep-alive \(self.keepAliveLogLabel, privacy: .public): turn reported failure — window NOT refreshed, next attempt after the interval")
                return true
            }
            // The refresh reached the API. The window is NOT restarted here:
            // a cache entry's lifetime runs from the START of the request
            // that writes or reads it, and generation time counts against
            // it, so stamping at completion would over-estimate how long the
            // entry has left by the whole turn's duration. `requestKeepAlive`
            // already stamped at injection, which is that start.
            logger.notice("keep-alive \(self.keepAliveLogLabel, privacy: .public) completed")
            return true
        }
    }

    /// Optional OpenSession that owns this shim. Set by `WebViewContainer`
    /// so `isWorking` transitions reach the sidebar's icon.
    ///
    /// Bound at more than one point, and the EARLIEST one is load-bearing:
    /// `showErrorInWebView` can only report a launch failure if the bind
    /// preceding `start()` has already run. Nothing in the suite would catch
    /// that bind moving later.
    ///
    /// didSet re-syncs the session's asking flag against this shim's current
    /// internal state. On SSH reconnect a fresh shim inherits an existing
    /// OpenSession whose `isAsking` may still be true from the previous (now
    /// dead) shim — without this sync the raised-hand icon would linger
    /// until something else triggered `refreshAskingState`.
    weak var boundSession: OpenSession? {
        didSet {
            refreshAskingState()
            refreshWaitingState()
        }
    }

    /// In-flight `tool_permission_request` ids from extension → webview.
    /// When non-empty the user is being asked to approve something; the
    /// sidebar shows a "raised hand" icon while at least one is outstanding.
    private var pendingPermissionRequestIds = Set<String>()
    /// Arrival order of `pendingPermissionRequestIds`, for the attention line; may hold resolved ids.
    private var pendingPermissionRequestOrder: [String] = []
    /// The question of an AskUserQuestion seen in the assistant stream before its request arrives.
    private var streamAskLine: String?
    private var todoTracker = TodoTracker() {
        didSet {
            guard todoTracker.items != oldValue.items else { return }
            boundSession?.todo = todoTracker.progress
            sendToWebView(todoTracker.frame(working: isWorking))
        }
    }

    /// The `get_session_request`s in flight that load this conversation from its end.
    private var openingReplayIds: Set<String> = []

    /// Which session each `get_session_request` in flight asked for.
    private var replaySessionIds: [String: String] = [:]

    /// Not an older page (`before`), another session, or a subagent's transcript.
    nonisolated static func opensConversation(_ request: [String: Any]?, sessionId: String?) -> Bool {
        guard let request, let sessionId else { return false }
        return request["type"] as? String == "get_session_request" && !(request["before"] is String)
            && request["sessionId"] as? String == sessionId
    }

    /// A page that just loaded the conversation has no card yet, and a shim that
    /// just resumed it has no list.
    private func syncTodo(replayed messages: [[String: Any]]) {
        if !todoTracker.isSettled { todoTracker = .replaying(messages, working: isWorking) }
        if !todoTracker.items.isEmpty { sendToWebView(todoTracker.frame(working: isWorking)) }
    }

    /// The bound session's `attentionLine` names a request, not a turn end.
    private var attentionLineIsRequest = false

    /// Each outstanding request's `inputs` payload, keyed the same as
    /// `pendingPermissionRequestIds` and cleared everywhere that set is
    /// cleared. Exists so `applyPermissionDecision` can echo the tool's
    /// input back as `updatedInput` on an Allow — the real webview's Allow
    /// button does the same (see the capture doc's "verbatim" example), and
    /// a phone decision has nothing of its own to put there.
    private var pendingPermissionRequestInputs: [String: Any] = [:]
    /// Tool name per outstanding request, cleared with the inputs.
    private var pendingPermissionRequestToolNames: [String: String] = [:]
    /// The CLI's own `addRules` proposal per outstanding request, kept so an
    /// "always allow" from the phone can echo it back verbatim. Empty or
    /// absent means the CLI proposed nothing, and the phone is told not to
    /// offer the choice at all rather than being given a button that quietly
    /// behaves like plain Allow.
    private var pendingPermissionRequestSuggestions: [String: [Any]] = [:]

    /// Subset of `pendingPermissionRequestIds` whose `toolName` is
    /// `AskUserQuestion`. Tracked separately so resolving/cancelling an
    /// AskUserQuestion request can immediately clear
    /// `lastAssistantHadAskUserQuestion` instead of waiting for the next
    /// turn's `message_start` stream event.
    private var pendingAskUserQuestionRequestIds = Set<String>()

    var statusBarData: StatusBarData?
    weak var delegate: ShimProcessDelegate?
    private(set) var isIntentionalStop = false

    /// The model string the CLI resolved for this session, taken from the
    /// `system` / `init` event. This is the key space `result.modelUsage` is
    /// keyed by, which is why the context-meter lookup uses it rather than
    /// `StatusBarData.model`. See `mainModelUsage` for the measurements.
    ///
    /// Empty until the first `init` arrives. The CLI re-emits `init` on a
    /// mid-session `/model` switch (measured), so this tracks the current
    /// model rather than only the launch one.
    private var cliResolvedModel: String = ""

    /// When the current API request's first non-thinking `content_block_start` arrived;
    /// nil between requests. The status bar's output rate is the request's non-thinking
    /// output tokens over the time from here to `message_delta`.
    ///
    /// Thinking is excluded from both sides because its time is not on the wire. Thinking
    /// is not displayed, so its block streams one empty `thinking_delta`, and the block's
    /// start, its delta and `message_start` all land within a fraction of a second of the
    /// text block — measured on Opus 5.5 at effort high, 281 thinking tokens "took" 0.5 s.
    /// Counting them against any stream timestamp read 118 tok/s where the text streamed at
    /// 102. What is left is the rate the user watches the answer arrive at.
    private var outputRateStart: Date?
    private var outputRateSawThinking = false

    /// True once a canopy-bridge frame supplied the context window; the
    /// `result` branch then leaves `contextMax` to it.
    private var contextMaxFromBridge = false
    /// True once the canopy-bridge mod reported its Slack gate (`SlackNote.ready`).
    private(set) var slackGateReady = false
    /// Set when the mod left the worktree ahead of a `git worktree remove`, or
    /// when the spawn folder is gone and the transcript is filed in a checkout.
    private var checkoutAfterRemoval: URL?
    /// Asked for and not finished (`requestMove`). Its rules live in `SessionMove.Latch`.
    private var pendingMove: SessionMove.Latch? {
        // A move ended by a reset or stop leaves no trust alert behind.
        didSet { if let trust = moveTrust, pendingMove?.id != trust.moveId { endMoveTrust() } }
    }
    /// The trust question `pendingMove` is waiting on, and the host alert to take down when a viewer answers first.
    private var moveTrust: (moveId: String, race: SessionMove.TrustRace<ObjectIdentifier>,
                            hostAlert: SessionMove.HostTrustAlert?)?
    /// A move the previous daemon was still waiting on, until the CLI's `init` asks for it again.
    private var carriedMovePath: String?

    @MainActor
    init(workingDirectory: URL, resumeSessionId: String? = nil, model: String? = nil, effortLevel: String? = nil, permissionMode: PermissionMode = .acceptEdits, sessionTitle: String? = nil, statusBarData: StatusBarData? = nil, remoteHost: String? = nil, customApi: ModelProvider? = nil, claudeAccount: ClaudeAccount? = nil, resumeIdIsExistingTranscript: Bool) {
        self.workingDirectory = workingDirectory
        self.claudeAccount = remoteHost == nil ? claudeAccount : nil
        self.resumeSessionId = resumeSessionId
        self.resumeIdIsExistingTranscript = resumeIdIsExistingTranscript
        self.model = model
        self.effortLevel = effortLevel
        self.permissionMode = permissionMode
        self.sessionTitle = sessionTitle ?? ""
        self.statusBarData = statusBarData
        self.remoteHost = remoteHost
        if remoteHost == nil { carriedMovePath = SessionMove.CarriedMoves.take(resumeId: resumeSessionId) }
        self.customApi = customApi
        if let resumeSessionId,
           let savedTitle = SessionTitleStore.title(forSessionId: resumeSessionId),
           !savedTitle.isEmpty
        {
            let truncated = Self.truncatedTitle(savedTitle)
            self.sessionTitle = truncated
            self.generatedSessionTitle = truncated
            self.hasGeneratedTitle = true
            // A title the user typed is final: no regeneration, and no
            // extension title may replace it either. Without this the name
            // would survive the rename but not the next launch, which is the
            // harder failure to notice.
            self.userOwnsTitle = SessionTitleStore.isUserOwned(resumeSessionId)
            self.titleIsSettled = SessionTitleStore.isSettled(resumeSessionId)
        }
        if let resumeSessionId {
            // Seed title-generation context from the resumed conversation.
            // Without this the first post-resume prompt ("continue", "restart
            // server") is the only input and produces junk titles.
            self.promptHistory = Self.trimmedPromptHistory(
                ClaudeSessionHistory.loadUserPrompts(
                    sessionId: resumeSessionId, directory: workingDirectory,
                    allowRelocationScan: remoteHost == nil
                )
            )
        }
        super.init()
        Self.instances.add(self)
        if let remoteHost {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let remote = ClaudeAccountInfo.remote(host: remoteHost)
                DispatchQueue.main.async {
                    guard let self else { return }
                    let key = Self.rateLimitKey(remoteEmail: remote?.email,
                                                localEmail: ClaudeAccountInfo.current()?.email,
                                                host: remoteHost)
                    SharedRateLimitData.shared.noteResolved(host: remoteHost, key: key)
                    self.rateLimitBinding = .resolved(key)
                    logger.info("\(remoteHost, privacy: .public): rate limits attributed to \(key?.label ?? "the local account", privacy: .private)")
                    // The CLI has usually launched by now, so the first
                    // request (2 s after `launch_claude`) found no account and
                    // bailed; nothing else asks until a turn ends, and an idle
                    // pane would show no bars at all. Gated on `channelId`: if
                    // the launch has not happened yet that first request is
                    // still coming and would find the account set, while a
                    // request from here would consume the account's throttle
                    // without the `get_usage` half.
                    if self.channelId != nil { self.requestUsageUpdate() }
                }
            }
        } else if let claudeAccount = self.claudeAccount {
            // Same attribution as a remote session signed in elsewhere: this
            // session's usage belongs to the account's own record, not to
            // this Mac's default login.
            let dir = claudeAccount.configURL
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let email = ClaudeAccountInfo.inConfigDir(dir)?.email
                DispatchQueue.main.async {
                    guard let self else { return }
                    // An unreadable account falls back to its directory, a
                    // name no SSH host can share.
                    let key = Self.rateLimitKey(remoteEmail: email,
                                                localEmail: ClaudeAccountInfo.current()?.email,
                                                host: dir.path)
                    // A session that started before this directory was
                    // logged in fell back to the path; fold it into the email
                    // now known, as the SSH branch does for a host.
                    SharedRateLimitData.shared.noteResolved(host: dir.path, key: key)
                    self.rateLimitBinding = .resolved(key)
                    if self.channelId != nil { self.requestUsageUpdate() }
                }
            }
        } else {
            rateLimitBinding = .resolved(nil)
        }
        statusBarData?.cliVersion = extensionVersion ?? CCExtension.extensionVersion() ?? ""
        statusBarData?.remoteHost = remoteHost
        statusBarData?.accountName = self.claudeAccount?.name
        let dir = workingDirectory
        // Same relocation follow as the per-turn refresh, for the session that
        // arrives already moved rather than moving while Canopy watches: a
        // launch-restore snapshot stores the session's `origin.path`, which is
        // the directory it was SPAWNED in, so a session that entered a
        // worktree before the last quit comes back pointing at the root.
        //
        // Both the lookup and the read run off-main here; at the per-turn site
        // only the lookup is on the main actor, and it is cheap there ONCE the
        // path has resolved — before that, and for the whole life of a session
        // whose file never appears, it is this same full scan every turn,
        // because only hits are remembered. Here there is nothing to reuse yet,
        // so an on-main lookup would be `jsonlPath`'s full scan fallback at
        // every spawn — a brand-new session has no transcript, so the encoded
        // candidates always miss and the scan always runs. Note this is the only
        // lookup in this initializer that was moved: `Self.jsonlPath` for the
        // historic-tool-use-id snapshot and `loadUserPrompts` are both still
        // synchronous on main and both reach the same scan, so a brand-new
        // session pays it twice on main (~5 ms each here). Moving this one off
        // removes a third; it does not make the other two cheap.
        let sid = resumeSessionId
        let isLocal = remoteHost == nil
        nonisolated(unsafe) let barData = statusBarData
        DispatchQueue.global(qos: .utility).async {
            let effective = Self.branchDirectory(
                sessionId: sid, isLocal: isLocal, workingDirectory: dir
            )
            let vcsInfo = Self.detectVCSInfo(at: effective)
            DispatchQueue.main.async {
                // Assign on the nil branch too. Returning early instead leaves
                // the previous value standing, so a session that starts on a
                // branch and later detaches goes on naming the branch it is no
                // longer on — the same false claim rejecting the literal
                // "HEAD" was added to remove, only now invisible.
                barData?.vcsType = vcsInfo?.type ?? .unknown
                barData?.gitBranch = vcsInfo?.branch ?? ""
            }
        }
        // Restore cached context limits for immediate display on session resume
        let cachedMax = UserDefaults.standard.integer(forKey: Self.contextMaxKey(workingDirectory))
        if cachedMax > 0 { statusBarData?.contextMax = cachedMax }
        let cachedMaxOutput = UserDefaults.standard.integer(forKey: Self.maxOutputTokensKey(workingDirectory))
        if cachedMaxOutput > 0 { statusBarData?.maxOutputTokens = cachedMaxOutput }
        // Drop the retired pre-#108 keys for this directory as we pass them.
        // Nothing reads them any more. This only reaches directories that get
        // opened again, so one never revisited keeps its dead pair regardless
        // — the sweep is opportunistic, not a migration.
        UserDefaults.standard.removeObject(forKey: "statusBar.contextMax.\(workingDirectory.path)")
        UserDefaults.standard.removeObject(forKey: "statusBar.maxOutputTokens.\(workingDirectory.path)")
        if let sessionId = resumeSessionId {
            // Snapshot every historic `toolu_…` id in the existing JSONL so
            // `detectBackgroundTaskLaunch` can skip CLI replays of already-
            // logged assistant messages instead of tracking their bg ids as
            // "live" — see `historicToolUseIds` doc for the full rationale.
            //
            // Remote (SSH) sessions write JSONL on the other machine, so the
            // local path is unreachable — fall back to the empty set. The
            // visible impact is bounded: replayed turns self-clean because
            // the CLI re-emits each historic `result`, which freezes any
            // still-running rows and the following `message_start` clears
            // them. The residual flicker is limited to the *last* incomplete
            // turn's bg Agent rows — they stay "running" until the user's
            // next input triggers a fresh `message_start`. A proper fix
            // would need an SSH round-trip to snapshot the remote JSONL at
            // spawn time; deferred, since the current trade-off is small.
            //
            // The read runs off the main actor so a multi-MB session doesn't
            // stall the sidebar's click-to-open. The CLI needs several hundred
            // ms to boot Node, activate the extension, and start streaming
            // replay events; by the time the first replayed assistant
            // io_message arrives the historic set is normally populated. If a
            // detection genuinely races the loader, the completion continuation
            // purges any id it turns out to have been historic — bounded
            // flicker instead of stuck-forever.
            if remoteHost == nil,
               let path = Self.jsonlPath(
                   sessionId: sessionId, workingDirectory: workingDirectory
               )
            {
                self.historicJsonlBound = Self.jsonlFileSize(path: path) ?? 0
                let bound = self.historicJsonlBound
                self.agentJobsAwaitHistory = true
                Self.bgHistoricLoadQueue.async { [weak self] in
                    let ids = Self.extractToolUseIds(fromPath: path, upToOffset: bound)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.historicToolUseIds = ids
                        self.agentJobsAwaitHistory = false
                        // Same historic gate for the subagent activity list —
                        // `loadHistoricIds` atomically installs the set and
                        // returns the number of live rows purged (rows that
                        // raced in as "live" before the loader landed).
                        let subagentPurged = self.subagentTracker.loadHistoricIds(ids)
                        if subagentPurged > 0 {
                            self.statusBarData?.subagents = self.subagentTracker.rows
                        }
                        // Race-window reconcile: if a replayed assistant
                        // io_message arrived before the loader completed,
                        // its id is now in `pendingBackgroundTaskIds` even
                        // though the JSONL knew about it all along. Drop
                        // those entries so the hourglass clears instead of
                        // sticking on a ghost. Live ids launched by the
                        // current shim's own turns are, by construction,
                        // NOT in `ids` (they were written after `bound`).
                        var purged = 0
                        var subagentTransitioned = false
                        for id in Array(self.pendingBackgroundTaskIds.keys)
                        where ids.contains(id)
                        {
                            self.pendingBackgroundTaskIds.removeValue(forKey: id)
                            self.bgTaskIdMap.removeValue(forKey: id)
                            if self.subagentTracker.completeIfPresent(id: id, at: Date()) {
                                subagentTransitioned = true
                            }
                            purged += 1
                        }
                        if purged > 0 {
                            self.refreshWaitingState()
                        }
                        if subagentTransitioned {
                            self.statusBarData?.subagents = self.subagentTracker.rows
                        }
                        // `path` names the user's filesystem, and `notice`
                        // (unlike the `info` this was) persists to disk and
                        // into any sysdiagnose — so it drops to `.private`
                        // while the counts, which are what the line is read
                        // for, stay `.public`. Applied to every `[bg]` line
                        // carrying a path rather than only this one: the
                        // `warning`s persist identically, and a rule visible
                        // on one line and not its neighbour reads as an
                        // oversight rather than a decision.
                        logger.notice("[bg] historic toolu ids loaded count=\(ids.count, privacy: .public) purged=\(purged, privacy: .public) subagentPurged=\(subagentPurged, privacy: .public) subagentTransitioned=\(subagentTransitioned, privacy: .public) bound=\(bound, privacy: .public) path=\(path, privacy: .private)")
                    }
                }
            }
        }
    }

    /// Serial background queue for the init-time historic-id snapshot.
    /// Serial so concurrent session opens don't stack multi-MB disk reads
    /// onto the storage subsystem at once; `.utility` matches the
    /// surrounding non-critical init work (VCS branch detection uses the
    /// global utility queue).
    private static let bgHistoricLoadQueue = DispatchQueue(
        label: "sh.saqoo.Canopy.bgHistoricLoadQueue", qos: .utility
    )

    // MARK: - Lifecycle

    /// The id to hand the remote CLI, or nil to let it start fresh.
    ///
    /// Lifted out of `start()` because it is the decision the whole SSH resume
    /// path turns on and `start()` needs a live shim, so nothing could pin it.
    /// Both directions cost something real: loosen it and every NEW remote
    /// session dies on `--resume <placeholder>` (CLI exit 1), tighten it and
    /// resume silently stops happening, which is indistinguishable from this
    /// feature never having shipped.
    static func remoteResumeId(existingTranscript: Bool, resumeSessionId: String?) -> String? {
        guard existingTranscript, let id = resumeSessionId, !id.isEmpty else { return nil }
        return id
    }

    // MARK: - SPIKE: whole shim on the remote

    /// Where the remote's own Canopy install keeps the three things the shim
    /// needs.
    ///
    /// What the probe below actually does, since only one of the three is
    /// resolved: `extensionPath` is globbed on the remote (its directory name
    /// carries a version, so this side must not pin it) and tested only for
    /// being non-empty; `shim` is a hardcoded path tested with `-f`; `settings`
    /// is composed and never tested at all.
    struct SpikeRemotePaths {
        let shim: String
        let extensionPath: String
        let settings: String
    }

    /// Read once, at first access. An env var cannot change while the process
    /// runs, so a computed property would re-read it on every spawn — the same
    /// hot-path mistake `CANOPY_KEEPALIVE_MINUTES` already paid for.
    static let spikeRemoteShimEnabled: Bool =
        ProcessInfo.processInfo.environment["CANOPY_SPIKE_REMOTE_SHIM"] == "1"

    // No host validator here on purpose: the call site uses
    // `RemoteSessionHistory.isSpawnableHost`. A stricter one was written here
    // and deleted — it rejected forms ssh accepts (`fe80::1%en0`), which that
    // function's own doc predicts of any tighter pattern.

    private static var spikeRemotePathCache: [String: SpikeRemotePaths] = [:]

    /// Ask the remote where its Canopy lives. Cached per host.
    ///
    /// SPIKE-grade in three ways the design memo argues at length and this does
    /// not repeat: it blocks the main actor for a round trip with no hard
    /// deadline, only successes are cached (so a bad host pays that block on
    /// every spawn), and nothing ever invalidates an entry.
    ///
    /// The probe is fed over stdin (`bash -s`) because `ssh host cmd args…`
    /// hands its joined arguments to the remote LOGIN shell, which is fish on
    /// the hosts this was built against — and a standalone `VAR=value` is a
    /// parse error there. fish rejects the whole buffer before running
    /// anything, so the probe would produce nothing at all and exit 127.
    /// Measured on fish 4.9.3.
    static func spikeRemotePaths(host: String) -> SpikeRemotePaths? {
        if let cached = spikeRemotePathCache[host] { return cached }

        let probe = """
        set -u
        SUPPORT="$HOME/Library/Application Support/Canopy"
        EXT=$(ls -d "$SUPPORT/extensions/anthropic.claude-code-"* 2>/dev/null | sort -V | tail -1)
        SHIM=/Applications/Canopy.app/Contents/Resources/vscode-shim/index.js
        [ -n "$EXT" ] || exit 3
        [ -f "$SHIM" ] || exit 4
        echo "SHIM=$SHIM"
        echo "EXT=$EXT"
        echo "SETTINGS=$SUPPORT/settings.json"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
            "--", host, "bash", "-s",
        ]
        let inPipe = Pipe(), outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            logger.error("SPIKE: ssh probe failed to launch: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        // `F_SETNOSIGPIPE` is required here, not belt and braces: ssh exits
        // within milliseconds on an unresolvable host or a refused key, and the
        // write two lines down would then land on a pipe with no reader. The
        // reasoning and the measurement live at `start()`, for all four of the
        // sites that set this flag.
        //
        // Refused as well as logged: that write IS this probe, so there is
        // nothing left for it to do if the guard did not take. `start()`'s own
        // guard logs and continues, and says there why.
        guard fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            logger.error(
                "SPIKE: fcntl(F_SETNOSIGPIPE) failed: \(String(cString: strerror(errno)), privacy: .public)"
            )
            proc.terminate()
            return nil
        }
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: Data(probe.utf8))
        } catch {
            logger.error("SPIKE: ssh probe stdin write failed: \(error.localizedDescription, privacy: .public)")
            proc.terminate()
            return nil
        }
        try? inPipe.fileHandleForWriting.close()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        // Status and decode are separate guards so a decode failure cannot be
        // reported as `exit 0`. The failable initializer is deliberate:
        // `String(decoding:as:)` substitutes U+FFFD instead of failing, which
        // would let a mangled path through into the cache and on to `node`.
        // The whole-buffer-nil hazard this file records elsewhere does not
        // apply — that is about a multi-byte sequence split across two chunked
        // reads, and `readDataToEndOfFile()` returns a complete buffer.
        guard proc.terminationStatus == 0 else {
            logger.error("SPIKE: ssh probe exit \(proc.terminationStatus, privacy: .public)")
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else {
            logger.error("SPIKE: ssh probe output was not valid UTF-8")
            return nil
        }

        var found: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            found[String(line[line.startIndex..<eq])] = String(line[line.index(after: eq)...])
        }
        guard let shim = found["SHIM"], let ext = found["EXT"], let settings = found["SETTINGS"] else {
            logger.error("SPIKE: ssh probe returned no usable paths")
            return nil
        }
        let paths = SpikeRemotePaths(shim: shim, extensionPath: ext, settings: settings)
        spikeRemotePathCache[host] = paths
        logger.notice("SPIKE: resolved remote Canopy on \(host, privacy: .public)")
        return paths
    }

    /// Build the ssh argv that runs the remote shim.
    ///
    /// Every dynamic value is single-quoted, because ssh flattens its remote
    /// arguments into one string for the remote login shell — the same
    /// constraint `ssh-claude-wrapper.sh` documents. `exec` is used so the
    /// remote shell is replaced by node and there is no extra process between
    /// the SSH channel and the NDJSON.
    ///
    /// The `bash -s` trick the probe uses is NOT available here: stdin is the
    /// NDJSON channel, so this hands a command string to that same fish login
    /// shell. `q()`'s POSIX `'\''` idiom was verified to survive fish — but
    /// only the apostrophe was; fish also treats `\` as an escape inside single
    /// quotes, so a `cwd` containing one arrives mangled and a trailing one
    /// aborts the command. Recorded in the memo, not fixed here.
    ///
    /// **`--resume` and `--permission-mode` are inert.** `vscode-shim/index.js`
    /// parses both into `args` and reads neither again; they mirror the local
    /// spawn's argv. What resumes a remote session is `data-initial-session` →
    /// the extension's own precheck, which finds the transcript because on the
    /// remote it is local.
    ///
    /// **Nothing in the local environment reaches the remote CLI**, because ssh
    /// forwards none of it and the wrapper that used to serialize it is not in
    /// play. Model and effort are dropped silently; so is
    /// `CLAUDE_CODE_DISABLE_1M_CONTEXT`, so a non-1M Opus selection runs at 1M
    /// over there; so is a configured custom API provider, which is the one that
    /// matters — the conversation goes to an endpoint the user did not choose,
    /// with no log line and nothing visible. This branch does not yet refuse
    /// that combination.
    static func spikeSSHArguments(
        host: String,
        paths: SpikeRemotePaths,
        cwd: String,
        resumeSessionId: String?,
        permissionMode: PermissionMode
    ) -> [String] {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

        var remote = "exec node \(q(paths.shim))"
            + " --extension-path \(q(paths.extensionPath))"
            + " --cwd \(q(cwd))"
            + " --settings-path \(q(paths.settings))"
            + " --permission-mode \(q(permissionMode.rawValue))"
        if let id = resumeSessionId, !id.isEmpty {
            remote += " --resume \(q(id))"
        }

        return [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "--", host, remote,
        ]
    }

    // MARK: - Lifecycle (continued)
    //
    // Without it the SPIKE mark above swallows `start()` in Xcode's jump bar.

    /// Start the Node.js shim subprocess. Returns false if startup fails.
    @discardableResult
    func start() -> Bool {
        guard process == nil else {
            logger.warning("start() called while already running")
            return true
        }
        // A new extension process: no buffered frame describes its page, so any old cursor must miss.
        mirrorEpoch = UUID().uuidString
        mirrorRing = mirrorRing.map { MirrorFrameRing(floor: mirrorSeq, maxBytes: $0.maxBytes, maxFrames: $0.maxFrames) }

        guard let nodeInfo = NodeDiscovery.find() else {
            logger.error("Cannot start shim: Node.js >= 18 not found")
            showErrorInWebView("Node.js >= 18 not found. Install via Homebrew, mise, or nvm.")
            return false
        }

        guard let shimPath = Self.findShimPath() else {
            logger.error("Cannot find vscode-shim/index.js")
            showErrorInWebView("vscode-shim not found in app bundle.")
            return false
        }

        guard let extensionPath = CCExtension.extensionPath()?.path else {
            logger.error("Cannot start shim: CC extension not found")
            showErrorInWebView("Claude Code extension not found. Install it in VSCode first.")
            return false
        }
        extensionDirectory = URL(fileURLWithPath: extensionPath)
        extensionVersion = CCExtension.version(at: URL(fileURLWithPath: extensionPath))

        // Verify the working directory exists before starting the shim.
        // Skip for SSH remote sessions — the path is on the remote machine.
        if remoteHost == nil {
            let cwdPath = workingDirectory.path
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: cwdPath, isDirectory: &isDir) || !isDir.boolValue {
                logger.error("Working directory does not exist: \(cwdPath, privacy: .public)")
                showErrorInWebView("Directory not found: \(cwdPath)")
                return false
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeInfo.path)

        var args = [shimPath, "--extension-path", extensionPath, "--cwd", workingDirectory.path]
        if let sessionId = resumeSessionId {
            args.append(contentsOf: ["--resume", sessionId])
        }
        args.append(contentsOf: ["--permission-mode", permissionMode.rawValue])
        args.append(contentsOf: ["--settings-path", CanopySettings.shared.filePath.path])
        proc.arguments = args

        var env = Self.scrubbingCanopyAssignedKeys(ProcessInfo.processInfo.environment)
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path

        // So a skill's canopyctl reaches the daemon this session belongs to, Debug or Release.
        if remoteHost == nil { env["CANOPY_CONTROL_SOCK"] = DaemonPaths.current }

        // The CLI offers no `TodoWrite` without this (measured on 2.1.353, Opus 5.5
        // and Haiku 5.5). `TodoTracker` reads it.
        if remoteHost == nil, env["CLAUDE_CODE_ENABLE_TODO_TOOLS"] == nil {
            env["CLAUDE_CODE_ENABLE_TODO_TOOLS"] = "1"
        }

        if Self.setsCoordinatorEnv(local: remoteHost == nil, coordinator: boundSession?.coordinatorMode == true,
                                   resumesTranscript: resumeIdIsExistingTranscript) {
            env[Self.coordinatorModeEnvKey] = "1"
        }

        // Not in `canopyAssignedEnvKeys`: a user's own mod dirs must survive.
        if let bridgeMod = Self.installBridgeMod() {
            env["CLAUDE_CODE_PLUGIN_DIRS"] = Self.pluginDirs(prepending: bridgeMod, to: env["CLAUDE_CODE_PLUGIN_DIRS"])
            // The mod is what enters the worktree, so without it the CLI must
            // stay where the workspace is.
            if remoteHost == nil, !resumeIdIsExistingTranscript,
               let checkout = GitWorktree.checkoutOfWorktreeRoot(workingDirectory) {
                let transcriptExists = resumeSessionId.map {
                    Self.jsonlPath(sessionId: $0, workingDirectory: workingDirectory) != nil
                } ?? false
                if let entry = Self.worktreeEntry(
                    worktree: workingDirectory, mainCheckout: checkout, resumesTranscript: transcriptExists
                ) {
                    env["CANOPY_CLI_CWD"] = entry.cliDirectory.path
                    env["CANOPY_WORKTREE"] = entry.worktree.path
                    // A coordinator has no EnterWorktree, so the bridge's call fails and it blocks every tool.
                    if env[Self.coordinatorModeEnvKey] != nil { env[Self.coordinatorExtraToolsEnvKey] = "EnterWorktree" }
                    logger.notice("[worktree] CLI starts in the main checkout and enters the worktree")
                }
            }
        }

        // Ensure PATH includes directories where tools like rg (ripgrep) live.
        // macOS GUI apps inherit a minimal PATH (/usr/bin:/bin:...). We prepend the
        // Node.js binary's directory (which may come from mise/nvm) and Homebrew paths.
        // The CC extension uses system rg for @-mention file listing with gitignore support.
        // Put our `open` ahead of the system one, so a session watched from
        // another machine opens things on that machine. `OpenRedirect` and
        // canopy-remote-open.sh carry the reasoning; with nobody watching the
        // script is exactly the stock `open`, so this is inert by default.
        var extraPaths: [String] = []
        if let redirectBin = OpenRedirect.installScript() {
            extraPaths.append(redirectBin.path)
            env["CANOPY_OPEN_KEY"] = openRedirectKey
        }
        let nodeBinDir = (nodeInfo.path as NSString).deletingLastPathComponent
        extraPaths.append(nodeBinDir)
        // Homebrew (Apple Silicon and Intel)
        for p in ["/opt/homebrew/bin", "/usr/local/bin"] {
            if !extraPaths.contains(p) { extraPaths.append(p) }
        }
        let currentPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let existingPaths = Set(currentPath.split(separator: ":").map(String.init))
        let newPaths = extraPaths.filter { !existingPaths.contains($0) }
        if !newPaths.isEmpty {
            env["PATH"] = (newPaths + [currentPath]).joined(separator: ":")
        }

        // Hand back the name this session was last known by. A peer name lives
        // only as long as the CLI process that published it — the CLI deletes
        // its `~/.claude/sessions/<pid>.json` on exit — so without this a
        // `/rename` is lost on every restart and the CLI derives a fresh name.
        //
        // The CLI reads `CLAUDE_CODE_SESSION_NAME` (measured on 2.1.239: the
        // record comes back with that name and no `nameSource` field). It
        // reaches the CLI by inheritance — extension.js is what spawns it, and
        // Canopy only ever sets the shim's environment.
        //
        // That restored name is deliberately NOT re-pinned:
        // `PeerNameStore.isPinned` returns false for an absent source. What
        // makes the name survive the restart after this one is simply that the
        // store entry driving this restore is still there — nothing prunes it
        // below the cap.
        //
        // Only on resume, because a brand-new session has no id to look up
        // yet; and never for a remote session, whose CLI runs on the other
        // machine where this variable does not reach — and which is not a peer
        // in the first place (see the peer-name learnings).
        if remoteHost == nil,
           let resumeId = resumeSessionId,
           let remembered = PeerNameStore.shared.savedName(forSessionId: resumeId) {
            env["CLAUDE_CODE_SESSION_NAME"] = remembered
            // `notice`, not `info`: `info` is ring-buffer only and gone by
            // the time anyone reads back a "my name was not restored" report.
            logger.notice("restoring peer name for session")
        } else {
            // Never inherit this from the shell that launched Canopy: it
            // would name every new session identically, and the CLI would
            // then have to rename them apart as collisions. Not a persistence
            // hazard — `isPinned` refuses an absent `nameSource`, so none of
            // those names would be stored — but the sidebar would show one
            // name on every row. Same inheritance hazard
            // `SessionTitleGenerator` scrubs `CLAUDE_CODE_ENTRYPOINT` for.
            env.removeValue(forKey: "CLAUDE_CODE_SESSION_NAME")
        }

        Self.applyModelSelection(to: &env, model: model, effortLevel: effortLevel, remote: remoteHost != nil)
        if remoteHost == nil {
            let cleaned = UserDefaults.standard.bool(forKey: Self.legacyModelCleanedKey)
            let pairs = Self.localSettingsPairs(effortLevel: effortLevel, legacyModelCleaned: cleaned)
            let applied = pairs.isEmpty || Self.applyClaudeSettings(pairs)
            if !cleaned, applied { UserDefaults.standard.set(true, forKey: Self.legacyModelCleanedKey) }
        }

        // Pin the standard 200K context tier when the user picked a non-1M Opus model.
        // For 1M-eligible accounts the CLI force-appends "[1m]" to ANY opus model at
        // runtime (observed in the CC CLI ~2.1.x via internal, minified symbols — the
        // 1M-eligibility gate and the opus-id rewriter; names change every bundle, so
        // they're not cited here), so the model string alone — even the explicit
        // "claude-opus-4-8" — still resolves to the 1M variant. CLAUDE_CODE_DISABLE_1M_CONTEXT=1
        // turns that auto-upgrade off for this process. Scoped to opus (the only family
        // with this runtime upgrade) and skipped for "[1m]" selections so 1M still works.
        // For SSH remote sessions, ssh-claude-wrapper.sh forwards this var to the remote.
        if customApi == nil, let model, model.contains("opus"), !model.contains("[1m]") {
            env["CLAUDE_CODE_DISABLE_1M_CONTEXT"] = "1"
        }

        // SSH remote: pass wrapper path via env var (per-shim, not the shared
        // settings file). Writing to the settings file caused cross-window
        // interference and broke /resume when the wrapper was eagerly cleared
        // after the first CLI spawn.
        if let remote = remoteHost {
            guard let wrapperPath = Self.findWrapperPath() else {
                logger.error("SSH remote: wrapper script not found in bundle")
                showErrorInWebView("SSH remote mode failed: wrapper script not found. Try reinstalling Canopy.")
                return false
            }
            env["CANOPY_SSH_HOST"] = remote
            env["CANOPY_SSH_CWD"] = workingDirectory.path
            // At a fresh launch the EXTENSION passes no `--resume` — measured
            // on 2.1.263 by capturing the wrapper's argv, and by reading a live
            // LOCAL session's CLI argv, which has none either. On reconnect it
            // passes one; that is the other half of this claim, not an
            // amendment to it. CLAUDE.md used to claim a `--resume SESSION_ID`
            // flag; that line is corrected in the same change as this one.
            //
            // Deliberately an observation about this configuration and NOT a
            // property of the extension. Two drafts of this comment were wrong
            // in the same direction and the second is worth spelling out,
            // because the truth is narrower than "Canopy never sets it".
            //
            // `extension.js` builds `--resume=${…}` from `options.resume`, and
            // Canopy DOES populate that: `data-initial-session` becomes the
            // webview's `sessionId`, which it passes as `launch_claude.resume`.
            // What clears it is the extension's own local-disk precheck, which
            // runs only when the webview's `freshStartIfUnresumable()` is true
            // — `sessionId != nil && !isRemote && !showsAssistantReplies()`.
            // At a fresh launch that holds, the precheck fails to find a remote
            // transcript locally, and the flag is dropped: which is exactly
            // what the argv capture recorded, and all it can record.
            //
            // On RECONNECT it does not hold. `doReconnect` reuses the
            // WKWebView with the conversation on screen, so
            // `showsAssistantReplies()` is true — strictly, once the session
            // has had a non-synthetic assistant message, which any reconnect
            // worth resuming has — the precheck is skipped, and the extension
            // emits its own `--resume=` beside the one the wrapper appends.
            //
            // Grade the two halves apart. That the extension emits one there is
            // TRACED through `extension.js` and `doReconnect`, not captured on
            // a reconnect. What is measured is the CLI's response: given
            // `--resume=A --resume B` — the mixed spelling this pair actually
            // produces — it accepts both, exits 0, and B wins. The wrapper
            // appends last, so Canopy's id is the one that takes effect.
            // Harmless, and only because of an ordering nothing enforces.
            //
            // What the extension does at a fresh launch is resolve the session
            // off THIS machine's disk, which for a remote session finds nothing
            // and
            // starts a fresh conversation — announcing it only as a
            // `system/status` frame carrying `resumeDropped: true` — read out
            // of `extension.js` 2.1.263, not captured off the wire, which is
            // the weaker of the two kinds of evidence this repo distinguishes.
            // Canopy neither reads nor shows it, so the outcome is silent to
            // the USER rather than on the wire. So the remote CLI has to be
            // told directly, through the same env-var → wrapper-flag route
            // `--model` and `--effort` already take.
            //
            // Gated on the caller having CLAIMED the id names a real
            // transcript — see `OpenSession.resumeIdIsExistingTranscript` for
            // who is entitled to claim it, since most writers assert it from
            // provenance rather than checking. The CLI exits 1 on an
            // unresolvable `--resume` (measured), and every brand-new session
            // carries a placeholder id, so sending it unconditionally would
            // break new remote sessions to fix continued ones.
            // Scrubbed with the rest of Canopy's own keys where `env` is built;
            // what an inherited value costs HERE is a wrong conversation resumed,
            // or exit 1 on a new one.
            if let id = Self.remoteResumeId(
                existingTranscript: resumeIdIsExistingTranscript, resumeSessionId: resumeSessionId
            ) {
                env["CANOPY_REMOTE_RESUME"] = id
            }
            env["CANOPY_SSH_WRAPPER_PATH"] = wrapperPath
            // Ensure wrapper has execute permission (Xcode may strip +x on copy)
            if !FileManager.default.isExecutableFile(atPath: wrapperPath) {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperPath)
            }
            logger.info("SSH remote mode: host=\(remote, privacy: .public) wrapper=\(wrapperPath, privacy: .public)")
        } else {
            // Local session: clear any ssh-claude-wrapper.sh left in the shared
            // settings file by pre-env-var Canopy builds, so the CLI spawns
            // directly. User-configured custom wrappers are preserved.
            CanopySettings.shared.clearStaleSSHWrapper()
        }

        // Second login: the CLI and the extension both read CLAUDE_CONFIG_DIR,
        // and the CLI keys its Keychain item by that path. Synced first so the
        // account sees the default login's settings, hooks and transcripts.
        if let account = claudeAccount {
            ClaudeConfigDirSync.sync(account)
            env["CLAUDE_CONFIG_DIR"] = account.configDir
            logger.notice("Claude account: \(account.name, privacy: .public)")
        }
        // Why: `OpenSession.forkResumeOnAccountSwitch`. Only when this shim resumes that id.
        if let fork = boundSession?.forkResumeOnAccountSwitch, fork == resumeSessionId, resumeIdIsExistingTranscript {
            env["CANOPY_FORK_RESUME"] = fork
            logger.notice("Resuming \(fork, privacy: .public) as a copy on the new login")
        }

        // Custom API Provider: inject env vars before CLI starts.
        // These are read by the Claude CLI directly (ANTHROPIC_BASE_URL,
        // ANTHROPIC_AUTH_TOKEN, etc.) and map Anthropic model aliases to
        // third-party model ids.
        if let api = customApi, api.isEnabled {
            env["ANTHROPIC_BASE_URL"] = api.baseURL
            env["ANTHROPIC_AUTH_TOKEN"] = api.authToken.isEmpty ? "" : api.authToken
            // Remove inherited Anthropic key so it never leaks to a custom API endpoint
            env.removeValue(forKey: "ANTHROPIC_API_KEY")
            if !api.opusModel.isEmpty { env["ANTHROPIC_DEFAULT_OPUS_MODEL"] = api.opusModel }
            if !api.sonnetModel.isEmpty { env["ANTHROPIC_DEFAULT_SONNET_MODEL"] = api.sonnetModel }
            if !api.haikuModel.isEmpty { env["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = api.haikuModel }
            if !api.subagentModel.isEmpty { env["CLAUDE_CODE_SUBAGENT_MODEL"] = api.subagentModel }
            logger.info("Custom API: baseURL=\(api.baseURL, privacy: .private) opus=\(api.opusModel, privacy: .public) sonnet=\(api.sonnetModel, privacy: .public) haiku=\(api.haikuModel, privacy: .public) subagent=\(api.subagentModel, privacy: .public)")
        }

        // Marks this CLI session as hosted by Canopy — but its presence now
        // means something stronger than that. Claude Code's hooks inherit
        // the CLI's environment (measured), and Pager's notify-stop.sh
        // stands down a claude-sourced Stop event whenever it sees this var
        // set. So exporting it unconditionally would stand Pager down for
        // every Canopy session, including the default one, where
        // `settings.rosterEnabled` is off and `RosterNotifier.post` never
        // sends anything — zero notifications, not one from each side. The
        // variable's presence therefore means "Canopy will push for this
        // session," not merely "Canopy is hosting it," and Pager's hook
        // depends on that stronger reading. `willPost` shares
        // `RosterNotifier.post`'s own gate (this process allowed to push —
        // not a GUI whose local sessions run in the daemon — roster enabled, a
        // usable https endpoint, a resolvable machine id and Keychain secret) so this
        // check and the one that actually sends cannot drift apart.
        //
        // The value itself is otherwise informational; only its PRESENCE is
        // load-bearing, so "-" is a legitimate value and must not be an
        // empty string, which would read as absent.
        //
        // `boundSession` is set before `start()` on the main open/spawn path
        // (WebViewContainer's fresh-shim branch binds it before the expensive
        // `shim.start()` call), so this resolves to the real pane there. The
        // SSH reconnect path binds `boundSession` only after `start()` returns,
        // so a reconnecting shim always reports "-" here even though the
        // session already has a pane — accepted, since the value is advisory
        // and this only misses on that one path.
        // Decided ONCE, at spawn. Pager's hooks read it for the life of the
        // CLI, so turning the roster off, clearing the Keychain secret, or
        // editing the endpoint mid-session leaves every already-running
        // session exporting it while Canopy has stopped posting — a
        // permission request from one of those then reaches neither Pager nor
        // the phone. Known and accepted: an environment variable cannot be
        // revoked after spawn, and the alternative (the hook asking Canopy at
        // request time) is a different mechanism, not a fix to this one.
        // Restarting the session clears it. The same gap opens when the relay
        // answers 503 because no device is registered.
        if RosterNotifier.willPost {
            env["CANOPY_PANE"] = boundSession
                .flatMap { session in SessionStore.shared?.paneIndex(forSession: session.id) }
                .map(String.init) ?? "-"
        }

        // SPIKE — remote-shim boundary. Opt in with `CANOPY_SPIKE_REMOTE_SHIM=1`.
        //
        // Today's SSH remote moves ONLY the CLI spawn to the other machine, so
        // extension.js runs here and the local-disk assumptions it holds are
        // wrong: the transcript it replays, `workspace.fs` and `findFiles` all
        // resolve against this Mac.
        //
        // This branch moves the boundary up: the NDJSON pipe becomes the SSH
        // channel and the whole shim runs on the remote, where those are simply
        // local. Measured against studio by resuming a session whose project
        // directory does not exist here — the full transcript rendered.
        //
        // What moves is what the EXTENSION reads. `ShimProcess` stays here, so
        // what IT reads stays local — `handleOpenFile` and the background-task
        // JSONL scan are not fixed by this branch.
        //
        // With the flag absent nothing below runs, so the two routes A/B
        // against one build. Everything else — the deferred behavioural gaps,
        // the measurements, the wrong turns — is in
        // docs/superpowers/specs/2026-09-09-ssh-remote-boundary.md.
        if let remote = remoteHost, Self.spikeRemoteShimEnabled {
            // Both argv builders also pass `--`, which is the actual mechanism;
            // this check exists to produce a legible error instead of an ssh
            // usage message. Neither depends on the other being present.
            //
            // The guard is at the call site rather than inside the two spike
            // helpers, so a future second caller gets no protection from it —
            // stated because an earlier comment here claimed the two "cannot
            // disagree about what they accepted", which is a property of there
            // being one caller today, not of the code.
            guard RemoteSessionHistory.isSpawnableHost(remote) else {
                logger.error("SPIKE: refusing host that ssh would read as an option: \(remote, privacy: .public)")
                showErrorInWebView(
                    "SPIKE remote shim: refusing to use \"\(remote)\" as an SSH host — "
                        + "it could be read as an ssh option."
                )
                return false
            }
            guard let paths = Self.spikeRemotePaths(host: remote) else {
                logger.error("SPIKE: cannot resolve remote shim paths on \(remote, privacy: .public)")
                showErrorInWebView(
                    "SPIKE remote shim: could not resolve Canopy paths on \(remote). "
                        + "Is Canopy installed there?"
                )
                return false
            }
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = Self.spikeSSHArguments(
                host: remote,
                paths: paths,
                cwd: workingDirectory.path,
                resumeSessionId: resumeSessionId,
                permissionMode: permissionMode
            )
            // The wrapper must NOT be in play here. In spike mode the CLI is
            // spawned by the REMOTE extension as an ordinary local child; a
            // surviving `CANOPY_SSH_HOST` would arm `vscode-shim/index.js`'s
            // fs/spawn patches and make the remote shim ssh back to itself.
            // SSH does not forward environment anyway, so this is belt and
            // braces — but the belt is what stops a future reader assuming
            // these reach the far side.
            //
            // This clears ALL of `canopyAssignedEnvKeys`, not just the SSH
            // trio: `CANOPY_REMOTE_MODEL`/`_EFFORT` (the launcher's model
            // selection, which therefore reaches nothing — known gap 4) and
            // `CANOPY_PANE` (Pager's stand-down marker) go with them.
            //
            // Uses the shared helper rather than an inline loop, because
            // `scrubbingCanopyAssignedKeys`'s own doc says a per-site
            // `removeValue` is "a list that only one of them ever has all of" —
            // and the first draft here was a third such site.
            env = Self.scrubbingCanopyAssignedKeys(env)
            logger.notice("SPIKE: running shim on \(remote, privacy: .public)")
        }

        proc.environment = env

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr

        // A write into a pipe whose reader is gone raises SIGPIPE, whose
        // default disposition KILLS the process; nothing under `Sources/`
        // installs `signal(SIGPIPE, SIG_IGN)`. **The `do/catch` around the
        // write is not protection** — the signal is delivered inside `write(2)`,
        // so nothing is thrown and the catch never runs. That is the whole
        // reason this line exists, and it is the part everyone gets wrong.
        //
        // Not socket-only, which was asserted twice and measured twice:
        // `man 2 fcntl` documents the flag for "a write fails on a pipe or
        // socket", and on a `Process` stdin pipe the default gives exit 141
        // (128 + 13) while the flag makes the write throw `EPIPE` with the
        // process alive.
        //
        // It is reachable because a dead shim can stay reachable — several
        // timer- and event-driven writers reach a `ShimProcess` through the
        // session, and nothing on those paths asks whether the child is still
        // running. Tracing which ones is deliberately NOT recorded here: three
        // review rounds each falsified the previous round's route, and the flag
        // does not depend on any of them being the live one.
        //
        // A process-wide `signal(SIGPIPE, SIG_IGN)` would cover every fd at
        // once, including any added later, and would need no per-site rule.
        // It is not used here because it is a wider change than this fix — it
        // silences the signal for every write the app makes, not just the ones
        // whose reader is a subprocess — and that is a decision to take on its
        // own, not as a side effect of a bug fix.
        //
        // What it is NOT is dangerous to the children, and this comment used to
        // say it was. Measured: with `SIG_IGN` set, a child spawned through
        // Foundation `Process` reads SIG_DFL, because `Process` resets the
        // disposition; only a bare `posix_spawn` passes the ignore through.
        // Canopy spawns through `Process`, so nothing it launches directly
        // would inherit the ignore. Deeper descendants — the CLI, and `ssh`
        // under the wrapper — are the shim's children rather than Canopy's,
        // and what they inherit is whatever the shim has, not what Canopy set.
        //
        // Logged rather than refused, unlike the probe above: a failing `fcntl`
        // on a fresh pipe fd would almost certainly be systemic, so refusing
        // would turn a latent exposure into every session failing to start.
        // The cost is one-directional — the kill is back, and this line is the
        // only trace it was ever prevented.
        if fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 {
            logger.error(
                "fcntl(F_SETNOSIGPIPE) failed on shim stdin: \(String(cString: strerror(errno)), privacy: .public)"
            )
        }

        self.stdinPipe = stdin
        self.stdoutPipe = stdout
        self.stderrPipe = stderr
        self.process = proc

        // Read stdout — NDJSON from shim
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // Only disable on true EOF (process exited). Spurious empty reads
                // from a still-running process would permanently kill the handler.
                if self?.process?.isRunning != true {
                    handle.readabilityHandler = nil
                }
                return
            }
            self?.handleStdoutData(data)
        }

        // Read stderr — shim logs + CLI exit detection
        // Use nonisolated(unsafe) to satisfy Sendable requirements — the closure
        // only dispatches to main thread, never accesses self directly.
        nonisolated(unsafe) let weakSelf = self
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let str = String(data: data, encoding: .utf8), !str.isEmpty else {
                // A multi-byte character straddling two reads makes the WHOLE
                // chunk undecodable, and Japanese output puts that boundary in
                // the common case rather than the rare one. Nothing reassembles
                // it — see the KNOWN GAP below — so the least that can be done
                // is not to drop it in silence.
                logger.error("[shim] undecodable stderr chunk, \(data.count) bytes dropped")
                return
            }
            for line in str.split(separator: "\n") {
                // Every `[cjk-emphasis]` line — the armed announcement, the
                // per-turn tally, the shape dump — is a record someone reads
                // back later, and `info` lives only in an in-memory ring
                // buffer, so a `--start/--end` query minutes afterwards
                // returns nothing.
                //
                // KNOWN GAP: `availableData` is a pipe chunk, not a line, so
                // a tally split across two reads loses the prefix on its
                // second half and that half lands at `info` after all. A
                // line buffer was tried and reverted: holding a residual
                // across the undecodable-chunk path above glued unrelated
                // fragments into one line, which then matched this prefix and
                // the CLI-exit substring below — fabricating records rather
                // than losing one. Losing a line occasionally beats inventing
                // one. The same exposure has always applied to the exit
                // detection two lines down.
                //
                // Each side's spelling of the prefix can be pinned but their
                // agreement cannot: `cjk-emphasis-stream.test.js` pins the JS
                // side's, and nothing pins this literal or `window.js`'s.
                // `[keychain-guard]` (keychain-login-guard.js) is read back later for the same reason.
                if line.hasPrefix("[cjk-emphasis]") || line.hasPrefix("[keychain-guard]") {
                    logger.notice("[shim] \(line, privacy: .public)")
                } else {
                    logger.info("[shim] \(line, privacy: .public)")
                }
                // Detect CLI subprocess exit from extension error log
                if line.contains("process exited with code") || line.contains("process terminated by signal") {
                    let lineStr = String(line)
                    DispatchQueue.main.async {
                        weakSelf.handleCLISubprocessExit(lineStr)
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] process in
            logger.info("Shim exited with status \(process.terminationStatus)")
            let pid = process.processIdentifier
            // Best-effort descendant cleanup — some may already be reparented to launchd.
            // Only needed for unexpected exits (stop() collects them before terminating).
            let orphans = Self.collectDescendants(of: pid)
            if !orphans.isEmpty {
                logger.info("Found \(orphans.count) orphan descendants after shim exit: \(orphans)")
                Self.killProcessTree(orphans)
            }
            DispatchQueue.main.async {
                self?.handleProcessExit(status: process.terminationStatus, pid: pid,
                                        signaled: process.terminationReason == .uncaughtSignal)
            }
        }

        do {
            try proc.run()
            // In spike mode the process is ssh and `nodeInfo.path` names a local
            // binary that was never executed — reporting it there contradicted
            // the `SPIKE: running shim on <host>` notice three lines earlier.
            let launched = (remoteHost != nil && Self.spikeRemoteShimEnabled)
                ? "ssh (remote node)" : nodeInfo.path
            logger.info("Shim started: PID \(proc.processIdentifier), node=\(launched, privacy: .public)")
            return true
        } catch {
            logger.error("Failed to start shim: \(error.localizedDescription, privacy: .public)")
            // Names what was actually spawned; in spike mode that is ssh, and
            // the thrown error is about ssh rather than about node.
            let what = (remoteHost != nil && Self.spikeRemoteShimEnabled) ? "ssh" : "Node.js"
            showErrorInWebView("Failed to start \(what): \(error.localizedDescription)")
            self.process = nil
            self.stdinPipe = nil
            self.stdoutPipe = nil
            self.stderrPipe = nil
            return false
        }
    }

    /// How a wait in `whenPanelLookKnown` ended.
    enum PanelLookOutcome {
        case known(WebViewLook)
        /// The host stopped or died before it reported. `reattach`: the stop is
        /// a restart, and the session is running again under a new shim.
        /// `endReason`: what clients are told about why the session ended.
        case cancelled(reattach: Bool, endReason: String?)
    }

    /// Runs `body` once the host's look is known, or once the wait is cancelled
    /// because this host is going away. Either one that already happened runs
    /// it before this returns. A later different report does not call waiters
    /// again: the page they were waiting to describe has been sent.
    func whenPanelLookKnown(_ body: @escaping @MainActor (PanelLookOutcome) -> Void) {
        if let panelLookCancellation {
            body(panelLookCancellation)
            return
        }
        if panelLookSettled, let panelLook {
            body(.known(panelLook))
            return
        }
        panelLookWaiters.append(body)
    }

    /// Records the host's choice and, the first time, releases whoever is
    /// waiting to write a page. A different choice after that is recorded for
    /// pages written later and does not reload a page that has booted: the
    /// webview reads `data-look` once, and a reload would send a second `init`
    /// to the live host with the session id the loader captured.
    func publishPanelLook(_ look: WebViewLook) {
        guard !isIntentionalStop, panelLookCancellation == nil else { return }
        let first = !panelLookSettled
        let changed = first || panelLook != look
        panelLook = look
        panelLookSettled = true
        guard changed else { return }
        logger.notice("[look] host page is \(look.rawValue, privacy: .public)")
        guard first else { return }
        let waiters = panelLookWaiters
        panelLookWaiters.removeAll()
        for waiter in waiters { waiter(.known(look)) }
        loadEntryForLook?(look)
    }

    /// The host is stopping or already gone. Each waiter is told, so an attach
    /// held for the look is answered instead of left to the client's deadline;
    /// the connection is not attached to this shim yet, so `disconnectMirrors`
    /// does not reach it.
    private func cancelPanelLookWaiters(reattach: Bool, endReason: String?) {
        loadEntryForLook = nil
        guard panelLookCancellation == nil else { return }
        let outcome = PanelLookOutcome.cancelled(reattach: reattach, endReason: endReason)
        panelLookCancellation = outcome
        let waiters = panelLookWaiters
        panelLookWaiters.removeAll()
        for waiter in waiters { waiter(outcome) }
    }

    /// `workbench.action.reloadWindow`. The extension computes `WindowLook`
    /// once, at startup, so the session has to start again before a saved
    /// `claudeCode.newLook` changes the host or the page.
    private func reloadWindowForExtension() {
        guard !isIntentionalStop, !didRequestWindowReload else { return }
        didRequestWindowReload = true
        guard let session = boundSession, let store = SessionStore.shared else {
            logger.error("[look] reloadWindow with no session to restart")
            return
        }
        logger.notice("[look] extension asked to reload the window")
        store.reloadForExtensionHost(session)
    }

    /// `mirrorEndReason` tells attached clients the session ended rather than dropping them (#278),
    /// so a Mac that did not ask for the stop closes its pane instead of offering Retry.
    /// Only for a stop that ends the session: a restart must stay a drop. `mirrorsReattach` is for a
    /// restart whose caller starts the session again in the same main-actor turn, so a client told to
    /// re-attach finds it running; without it the drop is bare and a Mac pane offers Retry.
    func stop(mirrorEndReason: String? = nil, mirrorsReattach: Bool = false) {
        if process?.isRunning == true { recordTurnInterrupted(.stopped) }
        isIntentionalStop = true
        // Before disconnect. A look that arrives as this process dies must not
        // complete an attach against a shim that is going away, or reload a
        // page `restartSession` is about to drop.
        cancelPanelLookWaiters(reattach: mirrorsReattach, endReason: mirrorEndReason)
        disconnectMirrors(reason: mirrorEndReason, reattach: mirrorsReattach)
        // Clear the destination here too, whatever the connections' detaches
        // did. A crash still leaves the file; the key is per process, so a
        // stale one is never read again.
        OpenRedirect.clear(key: openRedirectKey)
        openRedirectOutbox?.stop()
        openRedirectOutbox = nil
        // **Before the early return, and before stdin closes.** The queue's
        // whole loss story is "the count is in the log", and on this path it
        // was not: `stop()` does not reach `resetActivityState` synchronously
        // and may not reach it at all. It runs from `handleProcessExit` by
        // way of the termination handler — a
        // `DispatchQueue.main.async` hop that `SessionStore`'s shim swap can
        // miss entirely (its own comment records the weak capture that drops
        // it). Worse than the missing line: `stop()` closes stdin and then
        // blocks the main queue collecting and killing the process tree, so a
        // drain tick due in that window fires the moment it returns and
        // writes a user's prompt into a closed pipe — where the failure
        // surfaces as a generic stdin error, having already logged
        // "injected".
        //
        // **This does NOT cover quit**, and reading it as though it does was
        // the first revision's mistake. `applicationWillTerminate` never
        // calls `stop()` on a live owned shim — its own comment says so, and
        // `stopOrphanedSessions()` skips owned shims by construction — so on
        // the headline quit path the queue still dies with no line at all. A
        // `deinit` would not help either; deinits do not run at process exit.
        discardQueuedPhoneReplies()
        guard let proc = process, proc.isRunning else { return }

        // Capture the peer name before the CLI deletes its record on exit.
        // Renames are only ever seen by the poll (an in-place write fires no
        // directory event), so without this a `/rename` followed by closing
        // the session inside one poll interval is lost. One small directory
        // read, on a path that is already about to tear down a process tree.
        PeerNameStore.shared.captureNow()

        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdinPipe?.fileHandleForWriting.closeFile()

        // Collect entire process tree BEFORE terminating parent (pgrep -P fails after parent exits)
        descendantPids = Self.collectDescendants(of: proc.processIdentifier)
        proc.terminate()

        // Kill all descendants: SIGTERM first, SIGKILL after brief wait
        Self.killProcessTree(descendantPids)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let dict = message.body as? [String: Any] else { return }
        let sender = message.webView
        handleWebviewMessage(dict, sender: sender, isPrimary: sender != nil && sender === webView)
    }

    /// An attached client, as `uiTarget` sees it.
    struct UIClient: Equatable {
        /// Asked for UI frames at attach; a phone never does.
        let acceptsUI: Bool
        /// On this Mac, over the daemon's local socket.
        let isLocal: Bool
    }

    /// Which attached client shows a UI request: the one that asked, when it takes
    /// UI frames. Otherwise, with `fallback`, a local one (the desk the daemon is on),
    /// then any; `mirrors` is a dictionary, so among remote Macs the pick is arbitrary.
    nonisolated static func uiTarget(requester: Int?, clients: [UIClient], fallback: Bool = true) -> Int? {
        if let requester, clients.indices.contains(requester), clients[requester].acceptsUI { return requester }
        guard fallback else { return nil }
        return clients.firstIndex { $0.acceptsUI && $0.isLocal } ?? clients.firstIndex(where: \.acceptsUI)
    }

    /// The mode a webview asks for (extension 2.1.283's `set_permission_mode` request), or nil.
    nonisolated static func requestedPermissionMode(_ message: [String: Any]) -> PermissionMode? {
        guard message["type"] as? String == "request",
              let request = message["request"] as? [String: Any],
              request["type"] as? String == "set_permission_mode",
              let raw = request["mode"] as? String else { return nil }
        return PermissionMode(rawValue: raw)
    }

    /// A webview→host message from a `MirrorServer` connection.
    func receiveFromMirror(_ dict: [String: Any], from sink: any MirrorSink) {
        handleWebviewMessage(dict, sender: sink, isPrimary: false)
    }

    private func answerInitFromCache(_ response: [String: Any], requestId: String, to sink: any MirrorSink) {
        var cached = response
        if var state = cached["state"] as? [String: Any] {
            state["sweptStaleChannels"] = false
            cached["state"] = state
        }
        logger.notice("[mirror] init answered from cache for \(requestId, privacy: .public)")
        post(["type": "from-extension",
              "message": ["type": "response", "requestId": requestId, "response": cached] as [String: Any]],
             to: sink)
    }

    /// A pane-less session has no webview to send `init` and `launch_claude`; this sends both. No-op when any client holds or opened a channel.
    @discardableResult
    func launchHeadlessChannel() -> Bool {
        guard isLive, channelId == nil, !liveChannelOpen, webView == nil, mirrors.isEmpty else { return false }
        headlessInitInFlight = cachedInitResponse == nil
        // `init` first: its response becomes `cachedInitResponse`, which a client attaching later is answered from.
        handleWebviewMessage(
            ["type": "request", "requestId": "canopy-headless-init-\(UUID().uuidString.lowercased())",
             "request": ["type": "init"] as [String: Any]],
            sender: nil, isPrimary: true)
        var launch: [String: Any] = ["type": "launch_claude", "channelId": "canopy-headless"]
        if remoteHost == nil { launch["cwd"] = workingDirectory.path }
        if resumeIdIsExistingTranscript, let resumeSessionId { launch["resume"] = resumeSessionId }
        handleWebviewMessage(launch, sender: nil, isPrimary: true)
        return true
    }

    /// The attached Mac that shows a UI request, when this shim has no webview of its own (the daemon).
    /// With `fallback` false, only the client that sent `requestId`.
    private func uiClient(for requestId: String?, fallback: Bool = true) -> (any MirrorSink)? {
        let entries = Array(mirrors)
        var requester: Int?
        if let requestId, case .mirror(let key)? = requestOwners[requestId] {
            requester = entries.firstIndex { $0.key == key }
        }
        let sinks = entries.map(\.value.sink)
        let clients = sinks.map { UIClient(acceptsUI: $0?.acceptsUI ?? false, isLocal: $0?.isLocalClient ?? false) }
        return Self.uiTarget(requester: requester, clients: clients, fallback: fallback).flatMap { sinks[$0] }
    }

    private var uiClients: [any MirrorSink] { mirrors.values.compactMap(\.sink).filter(\.acceptsUI) }

    /// Alerts forwarded to a client and not answered yet.
    private var pendingAlerts = PendingUIAlerts<ObjectIdentifier>()

    private func sendNotificationResponse(_ requestId: String, button: String?) {
        sendToShim(["type": "notification_response", "requestId": requestId,
                    "buttonValue": button.map { $0 as Any } ?? NSNull()])
    }

    /// A Mac client's answer to an alert this shim forwarded to it.
    func receiveUIAnswer(_ answer: MirrorUIAnswer, from sink: any MirrorSink) {
        if receiveMoveTrustAnswer(answer, from: sink) { return }
        switch pendingAlerts.answer(requestId: answer.requestId, button: answer.button, from: ObjectIdentifier(sink)) {
        case .accept(let button):
            sendNotificationResponse(answer.requestId, button: button)
        case .unknown:
            logger.notice("alert answer for \(answer.requestId, privacy: .public) ignored: not pending")
        case .wrongClient:
            logger.error("alert answer for \(answer.requestId, privacy: .public) ignored: from a client it did not go to")
        }
    }

    private func handleWebviewMessage(_ incoming: [String: Any], sender: (any MirrorSink)?, isPrimary: Bool) {
        var dict = incoming
        if let mode = Self.requestedPermissionMode(incoming) {
            // Kept so a later attach's synthetic status and the daemon's session row show the live mode.
            permissionMode = mode
            boundSession?.permissionMode = mode
        }

        if TerminalMention.shimAnswers(isLocal: remoteHost == nil, isPrimary: isPrimary, hasOwnWebView: webView != nil),
           let session = boundSession, let webView,
           let answer = TerminalMention.localAnswer(dict, contents: { session.terminal.mentionContents() }) {
            logger.notice("@terminal answered in the shim: \(answer.summary, privacy: .public)")
            webView.deliver(answer.frame)
            return
        }

        // SSH panes do not opt into tabs, but Start sends `new_conversation_tab` with
        // `task` regardless (`ConversationTabRouting`). Answer those here; others keep going.
        if isPrimary, remoteHost != nil, let tab = ConversationTabRouting.submittedTask(dict), let session = boundSession {
            logger.notice("suggested task: ssh pane, \(tab.task?.prompt.count ?? 0, privacy: .public) chars, mode \(tab.task?.permissionMode ?? "-", privacy: .public)")
            (sender ?? webView)?.deliver(ConversationTabRouting.response(kind: "new_conversation_tab", requestId: tab.requestId))
            SessionStore.shared?.openConversationTab(tab, from: session)
            return
        }
        if isPrimary, let session = boundSession,
           let task = ConversationTabRouting.takeStartTask(pending: &session.pendingStartTask, message: dict,
                                                          canDeliver: webView != nil) {
            webView?.deliver(ConversationTabRouting.startTaskFrame(for: task))
            logger.notice("suggested task: delivered \(task.prompt.count, privacy: .public) chars, mode \(task.permissionMode ?? "-", privacy: .public)")
        }

        // Multi-client fan-in. Every webview mints its own channel and its
        // own handshake; the extension must see exactly one of each.
        //   - `init` from a non-primary webview is answered from the cached
        //     `init_response` (see `cachedInitResponse` for why forwarding
        //     it kills the session).
        //   - `launch_claude` while a channel is live is swallowed and that
        //     webview's channel is mapped onto the live one; while none is
        //     live it is forwarded and BECOMES the live one, whichever
        //     webview sent it.
        //   - anything else carrying the sender's own channel is rewritten
        //     onto the live channel; a request's id is remembered so the
        //     response finds its way back.
        let msgType = dict["type"] as? String ?? "?"
        let mirrorKey: ObjectIdentifier? = sender.flatMap { mirrors[ObjectIdentifier($0)] != nil ? ObjectIdentifier($0) : nil }

        if let mirrorKey, let sender, msgType == "request",
           (dict["request"] as? [String: Any])?["type"] as? String == "init",
           let requestId = dict["requestId"] as? String
        {
            if let cached = cachedInitResponse {
                answerInitFromCache(cached, requestId: requestId, to: sender)
                return
            }
            if headlessInitInFlight {
                initsAwaitingHeadlessResponse.append((requestId: requestId, mirror: mirrorKey))
                logger.notice("[mirror] init parked until the headless init_response lands")
                return
            }
            // A session started for a mirror (`SessionStore.startHeadlessSession`)
            // has no pane here, so no primary will ever send the first init.
            // The extension holds no channel yet, so there is nothing for it
            // to close; the response is cached on the way back like any other.
            if webView == nil, !liveChannelOpen {
                requestOwners[requestId] = .mirror(mirrorKey)
                logger.notice("[mirror] init forwarded from a mirror: no primary webview on this session")
                sendToShim(["type": "webview_message", "message": dict])
                return
            }
            logger.error("[mirror] init dropped: no cached init_response yet, and forwarding it would close every live channel")
            return
        } else if isPrimary, primaryOwnChannel == nil, liveChannelOpen, !mirrors.isEmpty,
                  (dict["request"] as? [String: Any])?["type"] as? String == "init",
                  let requestId = dict["requestId"] as? String, var cached = cachedInitResponse, let webView
        {
            if var state = cached["state"] as? [String: Any] {
                state["sweptStaleChannels"] = false
                cached["state"] = state
            }
            // The primary arriving after a mirror started this session: a pane
            // taking a headless row while the mirror is still attached.
            // Forwarding its init would close the mirror's live channel.
            // A primary that has launched before (`primaryOwnChannel` set) is a
            // reload and keeps the old path.
            logger.notice("[mirror] primary init answered from cache: a mirror holds the live channel")
            post(["type": "from-extension",
                  "message": ["type": "response", "requestId": requestId, "response": cached] as [String: Any]],
                 to: webView)
            return
        } else if msgType == "launch_claude", let cid = dict["channelId"] as? String, !cid.isEmpty {
            if let mirrorKey { mirrors[mirrorKey]?.channelId = cid } else if isPrimary { primaryOwnChannel = cid }
            // With no mirror attached this is the pre-mirror path verbatim:
            // every launch is forwarded, whatever the bookkeeping says.
            if !mirrors.isEmpty, liveChannelOpen, let live = channelId, live != cid {
                logger.notice("[mirror] launch_claude swallowed from \(mirrorKey == nil ? "primary" : "mirror", privacy: .public): channel \(cid, privacy: .public) ↔ live \(live, privacy: .public)")
                if let sender {
                    for frame in Self.joinStatusFrames(channelId: cid, permissionMode: permissionMode.rawValue) {
                        post(frame, to: sender)
                    }
                    for request in outstandingDialogRequests.values {
                        post(Self.retargeted(request, from: live, to: cid), to: sender)
                    }
                    for frame in Self.launchStateReplay(launchStateRequests, live: live, to: cid) {
                        post(frame, to: sender)
                    }
                    if !todoTracker.items.isEmpty { post(todoTracker.frame(working: isWorking), to: sender) }
                }
                return
            }
            liveChannelOpen = true
            // A launch with no `resume` is a new conversation.
            if !(dict["resume"] is String) { todoTracker = TodoTracker() }
            logger.notice("[mirror] launch_claude forwarded from \(mirrorKey == nil ? "primary" : "mirror", privacy: .public): channel \(cid, privacy: .public) is now live")
            // fall through: the existing intercept below assigns `channelId`
        } else {
            // The webview closes its own channel on restart (`/clear`) and the
            // extension does NOT echo that `close_channel` back, so it has to
            // be observed here or the next launch would be read as a second
            // client's and swallowed.
            let own: String? = mirrorKey.flatMap { mirrors[$0]?.channelId } ?? (isPrimary ? primaryOwnChannel : nil)
            if msgType == "close_channel", let closed = dict["channelId"] as? String,
               closed == channelId || closed == own
            {
                liveChannelOpen = false
            }
            // The extension closes every channel on the primary's `init`, without a `close_channel`.
            if isPrimary, msgType == "request", (dict["request"] as? [String: Any])?["type"] as? String == "init" {
                liveChannelOpen = false
            }
            // A response to an extension→webview request (a permission
            // dialog, an AskUserQuestion) was answered in ONE webview; the
            // others still show theirs, since the dialog is webview-local
            // state (measured: the mirror's dialog stayed open after the
            // primary's Yes had already let the tool run). `cancel_request`
            // aborts that request's controller in the receiving webview,
            // which is how the extension itself withdraws a request.
            if msgType == "response", let requestId = dict["requestId"] as? String {
                outstandingDialogRequests[requestId] = nil
            }
            if msgType == "response", let requestId = dict["requestId"] as? String, !mirrors.isEmpty || mirrorRing != nil {
                // Buffered even with no mirror attached: a phone that resumes must see the dialog withdrawn.
                let cancel = stampedForResume(["type": "from-extension",
                                               "message": ["type": "cancel_request", "targetRequestId": requestId] as [String: Any]])
                if let webView, !isPrimary { post(cancel, to: webView) }
                for (key, mirror) in mirrors where key != mirrorKey {
                    if let target = mirror.sink { post(cancel, to: target) }
                }
                logger.notice("[mirror] response \(requestId, privacy: .public) answered by \(isPrimary ? "primary" : "mirror", privacy: .public); cancel_request sent to the others")
            }
            if let own, let live = channelId, own != live {
                if dict["channelId"] as? String == own { dict["channelId"] = live }
                // `generate_session_title` carries the channel INSIDE
                // `request` rather than on the envelope (measured: the
                // extension answered `Channel not found: <mirror channel>`
                // with the top-level rewrite alone).
                if var request = dict["request"] as? [String: Any], request["channelId"] as? String == own {
                    request["channelId"] = live
                    dict["request"] = request
                }
            }
            // `start_speech_to_text` names the session in `sessionChannelId`: the sender's own
            // channel, or the id its pending `launch_claude` will carry (swallowed while a channel
            // is live). Left as is, the extension answers "Claude Code isn't running".
            if let live = channelId, let sid = dict["sessionChannelId"] as? String, sid != live,
               sid == own || (!mirrors.isEmpty && liveChannelOpen) {
                dict["sessionChannelId"] = live
            }
            if let requestId = dict["requestId"] as? String, msgType == "request",
               let request = dict["request"] as? [String: Any], request["type"] as? String == "get_session_request" {
                replaySessionIds[requestId] = request["sessionId"] as? String
            }
            if let requestId = dict["requestId"] as? String, msgType == "request",
               Self.opensConversation(dict["request"] as? [String: Any], sessionId: activeSessionId ?? boundSession?.resumeId) {
                openingReplayIds.insert(requestId)
            }
            if let requestId = dict["requestId"] as? String, msgType == "request", !mirrors.isEmpty {
                requestOwners[requestId] = mirrorKey.map { .mirror($0) } ?? .primary
                if let mirrorKey, let sender, Self.takesRemoteMcpAuth(sender),
                   (dict["request"] as? [String: Any])?["type"] as? String == "authenticate_mcp_server" {
                    remoteMcpAuthRequests[requestId] = mirrorKey
                }
            }
            if let mirrorKey {
                let requestType = (dict["request"] as? [String: Any])?["type"] as? String ?? "-"
                logger.notice("[mirror→shim] type=\(msgType, privacy: .public) request=\(requestType, privacy: .public) mirror=\(mirrorKey.hashValue, privacy: .public)")
            }
        }

        // Webview → host responses to permission requests close out the
        // `isAsking` flag on the bound OpenSession.
        trackPermissionResponse(dict)

        // Override permission mode in launch_claude from Canopy app settings
        if dict["type"] as? String == "launch_claude" {
            dict["permissionMode"] = permissionMode.rawValue

            let channelId = dict["channelId"] as? String ?? ""
            self.channelId = channelId.isEmpty ? nil : channelId
            sendToWebView(Self.syntheticPermissionStatus(channelId: channelId, permissionMode: permissionMode.rawValue))

            // Request initial rate limit data after a short delay (extension needs time to activate)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.requestUsageUpdate()
            }
        }

        // Backstop: any webview→host message scoped to a running Claude
        // session (io_message, request, interrupt_claude, etc.) carries
        // channelId on the top-level dict. Channel-agnostic messages (init,
        // get_claude_state, get_asset_uris, list_sessions) don't, and the
        // !cid.isEmpty guard correctly skips them. Since extension 2.1.280 this
        // fires on every session, ahead of `launch_claude`. Title generation no longer depends on channelId at all
        // (it runs the CLI directly); what breaks without this is everything
        // gated on `channelId`.
        // Deleting the backstop and testing titles would therefore look fine.
        // First non-empty channelId wins; once set, only the launch_claude
        // handler above is allowed to replace it.
        if self.channelId == nil,
           let cid = dict["channelId"] as? String, !cid.isEmpty
        {
            let msgType = dict["type"] as? String ?? "?"
            logger.notice(
                "channelId recovered via backstop from \(msgType, privacy: .public) message"
            )
            self.channelId = cid
        }

        // A Bool, not the text: `maybeGenerateTitle` takes no argument and
        // reads `promptHistory` itself. Keeping a `String?` named "description"
        // here implied the description still flowed somewhere.
        var sawUserPromptThisMessage = false

        // Start spinner when user sends a message and capture title text.
        if dict["type"] as? String == "io_message",
           let ioMsg = dict["message"] as? [String: Any],
           ioMsg["type"] as? String == "user"
        {
            isWorking = true

            // A real prompt is itself a cache refresh, so the interval
            // restarts here — the turn's first request; `trackCacheWindow`
            // stamps the rest of them at `message_start`, and nothing stamps
            // at a turn's END (`noteApiActivity` carries the reason why).
            // Stamping here also
            // keeps the gate honest while a long turn streams: without it
            // that session would read as "no activity for 50 minutes" and be
            // declined only by the `isWorking` check, one condition deep.
            noteApiActivity()
            if keepAliveInFlight {
                // Their turn may be queued behind ours, so the boundary between
                // the two is no longer knowable from the wire. Ending the
                // flight IS the disarm — a separate "contended" flag would only
                // make `consumeKeepAliveTraffic` return false, which clearing
                // the latch already does, while leaving a zombie latch until
                // the watchdog fires. The rest of our turn then reaches the
                // trackers and the screen: a visible miss, not data loss.
                endKeepAliveFlight()
                logger.info("keep-alive: user submitted mid-flight — swallow disarmed")
            }

            // Capture this user message's text for title generation.
            var userText: String?
            if let userMsg = ioMsg["message"] as? [String: Any] {
                if let content = userMsg["content"] as? [[String: Any]] {
                    let extracted = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if !extracted.isEmpty { userText = extracted }
                } else if let text = userMsg["content"] as? String, !text.isEmpty {
                    userText = text
                }
            }

            // Every user prompt is a chance to regenerate the title, until
            // the per-launch cap runs out. The old policy — stop as soon as one
            // AI title landed — is what made a session opening with "hi" keep
            // that name forever, which is the bug this replaced.
            if let userText {
                promptHistory.append(userText)
                promptHistory = Self.trimmedPromptHistory(promptHistory)
                lastUserMessageText = userText
                sawUserPromptThisMessage = true
            }
        }

        // Intercept requests from webview
        if var request = dict["request"] as? [String: Any],
           let reqType = request["type"] as? String
        {
            // Handle open_file: read file and show in ContentViewer directly.
            // open_content: show provided content in ContentViewer.
            if reqType == "open_file" {
                handleOpenFile(request, requestId: dict["requestId"] as? String)
                return
            }
            if reqType == "open_content" {
                handleOpenContent(request, requestId: dict["requestId"] as? String)
                return
            }
            if reqType == "open_user_settings_file" {
                handleOpenUserSettingsFile(requestId: dict["requestId"] as? String)
                return
            }

            // The extension still generates its own in-session title; Canopy
            // no longer consumes the result (see `applyTitleFromResponse`), so
            // the request is forwarded unmodified apart from `persist: false`
            // (the sidebar ignores `ai-title` records either way). Canopy used to rewrite the description too, to make that
            // title less persona-tainted — pointless once nothing reads it, and
            // the rewrite's own counter-instruction is the wording the
            // out-of-session route exists because it did not work.
            //
            // The request is not dropped: the webview issued it and may be
            // awaiting the response, and this side cannot see what it does with
            // it. So the cost of that generation is still paid — an accepted
            // limitation, and the only remaining reason a session still runs a
            // title generation inside its own context.
            if reqType == "generate_session_title" {
                request["persist"] = false
            }

            if reqType == "rename_tab" || reqType == "update_session_state" {
                // Track session ID for title persistence.
                if let sid = request["sessionId"] as? String, UUID(uuidString: sid) != nil {
                    adoptReportedSessionId(sid)
                }
                if let title = request["title"] as? String, !title.isEmpty {
                    let truncated = Self.truncatedTitle(title)
                    // Once an AI title (or fallback) has been applied, block
                    // raw webview titles — the extension keeps re-sending its
                    // stale internal title and would otherwise overwrite. Patch
                    // the request before forwarding so the extension host also
                    // sees Canopy's canonical title.
                    if hasGeneratedTitle, let generatedSessionTitle {
                        if truncated != generatedSessionTitle {
                            logger.debug("Ignoring stale webview title '\(truncated, privacy: .public)'; keeping '\(generatedSessionTitle, privacy: .public)'")
                        }
                        request["title"] = generatedSessionTitle
                        updateWindowTitle(generatedSessionTitle)
                        if let sid = activeSessionId ?? resumeSessionId {
                            SessionTitleStore.save(title: generatedSessionTitle, forSessionId: sid)
                        }
                    } else if !hasGeneratedTitle {
                        updateWindowTitle(truncated)
                    }
                }
            }

            dict["request"] = request
        }

        sendToShim(["type": "webview_message", "message": dict])

        // The launcher's prompt is submitted here, immediately after the spawn
        // request it belongs to, so the CLI sees the turn behind the process.
        //
        // It used to wait for the CLI's own `system/init`, on the reasoning
        // that init is the CLI announcing it will accept a turn. That is a
        // deadlock: `init` arrives in RESPONSE to a turn, so waiting for it
        // before sending one can never fire — the prompt is never sent, the
        // chat opens empty, and no log line says why. Measured against the CLI
        // directly, no Canopy in the path, on a fresh session: stdin held open
        // and silent for 12 s yields `system/hook_started`, `hook_response`
        // and `hook_progress` and nothing else; one turn written at t=12.0
        // yields `init` at t=12.21, then `status`, then the stream.
        // Corroborated from this side by dumping every distinct wire shape
        // reaching `extractStatusData` on extension 2.1.263 — `request`,
        // `response`, `system/status` (Canopy's own synthetic one, injected
        // above), the three `hook_*`, `auth_status`, no `init`. Three GUI runs
        // were spent reading the injection code before the shape was dumped at
        // the hook point, which is the rule CLAUDE.md already states for
        // exactly this.
        //
        // This is the only call site: the extension drops an io_message for a
        // channel it has not opened yet, with only a log warning.
        if dict["type"] as? String == "launch_claude" {
            sendPendingInitialPrompt()
        }
        if sawUserPromptThisMessage {
            maybeGenerateTitle()
        }
    }

    /// A launcher-born session runs on a freshly generated placeholder UUID and
    /// the CLI picks its own session id instead. NOT because the CLI ignores an
    /// id with no JSONL — a sentence that stood here and is deleted rather than
    /// corrected beside the new one: the id never reaches the CLI, because the
    /// extension resolves the session off local disk (see `start()`'s
    /// `CANOPY_REMOTE_RESUME` block). Handed to the CLI directly, as the SSH
    /// remote path does, an unresolvable `--resume` exits 1.
    /// Sync the real id back onto the owning OpenSession so the sidebar's
    /// open-vs-recents dedup and `openLocal`'s already-open check compare
    /// against the JSONL that actually exists — otherwise the same session
    /// shows twice (Open + Recents) and can be opened twice.
    private func backfillResumeId(_ sid: String) {
        guard let session = boundSession, session.resumeId != sid else { return }
        let stale = session.resumeId
        session.resumeId = sid
        // The copy has its own id now; the next shim resumes it plainly.
        if session.forkResumeOnAccountSwitch == stale { session.forkResumeOnAccountSwitch = nil }
        // The id the CLI just reported names a transcript it is writing, so the
        // flag's documented meaning becomes true here. Written immediately
        // beside the id it qualifies: leaving it false is how the field starts
        // describing something other than what it says, and the next shim built
        // off this session would then decline to resume it. Only for a report
        // that actually CHANGES the id — one matching the stored id takes the
        // guard above, where it is either already flagged or is a local
        // session, which never reads the flag.
        session.resumeIdIsExistingTranscript = true
        logger.info("backfillResumeId \(stale, privacy: .public) -> \(sid, privacy: .public)")
        // A title generated before this first session-id report was saved
        // under the placeholder id (`activeSessionId ?? resumeSessionId`
        // fell through to the placeholder) — carry it over to the real id.
        SessionTitleStore.migrate(fromSessionId: stale, toSessionId: sid)
        if let store = SessionStore.shared, store.lastActiveResumeId == stale {
            store.lastActiveResumeId = sid
            SessionStorePersistence.saveLastActiveResumeId(sid)
        }
    }

    /// The CLI's session id, from a webview's `update_session_state` / `rename_tab`
    /// or from the CLI's own `system/init`.
    private func adoptReportedSessionId(_ sid: String) {
        let wasUnset = activeSessionId == nil
        activeSessionId = sid
        backfillResumeId(sid)
        // First time the CLI reports its id: it is alive, and on a
        // reconnect this is the proof the resume succeeded. Reset
        // the reconnect budget here rather than on shim spawn.
        if wasUnset { delegate?.shimProcessDidBecomeReady(self) }
        // Save any title that was generated before we had a session ID.
        // `userOwnsTitle` is checked here like on every other
        // automatic path: a generation that finished before the id
        // arrived must not land on top of a name the user typed in
        // the meantime. Narrow — `resumeSessionId` is almost always
        // set, so this rarely holds a value — but it is the one
        // automatic writer that used to skip the check.
        if let pending = pendingGeneratedTitle {
            pendingGeneratedTitle = nil
            if !userOwnsTitle {
                if !SessionTitleStore.save(title: pending, forSessionId: sid, settled: titleIsSettled) {
                    logger.warning("Generated title not persisted; it will not survive relaunch")
                }
                generatedSessionTitle = pending
            }
        }
    }

    /// The `session_id` of a CLI `system/init`, given the extension's unwrapped frame; nil for any other.
    nonisolated static func sessionIdFromInit(_ frame: [String: Any]) -> String? {
        guard frame["type"] as? String == "io_message",
              let ioMsg = frame["message"] as? [String: Any],
              ioMsg["type"] as? String == "system", ioMsg["subtype"] as? String == "init",
              let sid = ioMsg["session_id"] as? String, UUID(uuidString: sid) != nil
        else { return nil }
        return sid
    }

    // MARK: - WebView Ready

    func webViewDidFinishLoad() {
        sendToShim(["type": "webview_ready"])

        // Force webview permission mode UI after a short delay
        // (webview needs time to process init_response first)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.syncPermissionModeToWebView()
        }
    }

    private func syncPermissionModeToWebView() {
        // NOTE: Do NOT send synthetic update_state here — it would reset authStatus to null
        // because update_state handler does: this.authStatus.value = state.authStatus ?? null.
        // Permission mode sync is handled via synthetic system/status io_message in
        // the launch_claude intercept.
        logger.info("Permission mode will sync via system/status on launch_claude")
    }

    // MARK: - Claude Settings

    /// Model goes on the CLI's env (an in-session /model still wins; measured on CLI 2.1.332), effort does not:
    /// `CLAUDE_CODE_EFFORT_LEVEL` locks out /effort and the webview's picker, so effort stays in settings.json.
    nonisolated static func applyModelSelection(to env: inout [String: String], model: String?,
                                                effortLevel: String?, remote: Bool) {
        if remote {
            if let model, !model.isEmpty { env["CANOPY_REMOTE_MODEL"] = model }
            if let effortLevel, !effortLevel.isEmpty { env["CANOPY_REMOTE_EFFORT"] = effortLevel }
        } else if let model, !model.isEmpty {
            env["ANTHROPIC_MODEL"] = model
            env[assignedModelMarkerKey] = model
        }
    }

    /// Marks an `ANTHROPIC_MODEL` as Canopy's, so a Canopy started inside a session drops it but keeps a user-exported one.
    nonisolated static let assignedModelMarkerKey = "CANOPY_ASSIGNED_MODEL"

    /// What a local launch writes to settings.json: a picked effort (Auto leaves the user's alone), and once the removal of the `model` older Canopy wrote.
    nonisolated static func localSettingsPairs(effortLevel: String?, legacyModelCleaned: Bool) -> [(key: String, value: String?)] {
        var pairs: [(key: String, value: String?)] = []
        if !legacyModelCleaned { pairs.append(("model", nil)) }
        if let effortLevel, !effortLevel.isEmpty { pairs.append(("effortLevel", effortLevel)) }
        return pairs
    }

    nonisolated static let legacyModelCleanedKey = "settings.legacyModelCleaned"

    /// Write or remove keys in ~/.claude/settings.json; a no-op change skips the write, since a write reformats the whole file and chezmoi then sees drift.
    @discardableResult
    static func applyClaudeSettings(
        _ pairs: [(key: String, value: String?)],
        claudeDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    ) -> Bool {
        let path = claudeDir.appendingPathComponent("settings.json")
        var dict: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: path.path),
           let data = try? Data(contentsOf: path), !String(decoding: data, as: UTF8.self).allSatisfy(\.isWhitespace) {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logger.error("settings.json exists but does not read as a JSON object; not writing \(path.path, privacy: .public)")
                return false
            }
            dict = parsed
        }
        var changed = false
        for (key, value) in pairs {
            if let value {
                if dict[key] as? String != value { dict[key] = value; changed = true }
            } else if dict.removeValue(forKey: key) != nil {
                changed = true
            }
        }
        guard changed else { return true }
        let desc = pairs.map { "\($0.key)=\($0.value ?? "nil")" }.joined(separator: ", ")
        do {
            try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: path)
            logger.notice("Applied ~/.claude/settings.json: \(desc, privacy: .public)")
            return true
        } catch {
            logger.error("settings.json write failed (\(desc, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Shim Path Discovery

    /// What `copyBridgeMod` copies, relative to the bundled mod. One missing from the bundle
    /// disables the whole mod.
    nonisolated static let bridgeModFiles = [
        ".claude-plugin/plugin.json",
        "hooks/hooks.json",
        "hooks/register.ts",
        "skills/find-session/SKILL.md",
        "skills/find-session/find_sessions.py",
        "skills/move-session/SKILL.md",
        "skills/remote-peers/SKILL.md",
        "skills/job-watch/SKILL.md",
        "bin/canopyctl",
    ]

    /// Copies the bundled canopy-bridge mod into Application Support. The CLI
    /// writes type files into a plugin folder; doing that inside the signed
    /// bundle would break the signature, so the live copy lives outside it.
    nonisolated static func installBridgeMod() -> String? {
        guard let sourceRoot = Self.bridgeModSourceURL() else {
            logger.error("[bridge] canopy-bridge missing from the app bundle")
            return nil
        }
        let destRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy/mods/\(Bundle.main.bundleIdentifier ?? "Canopy")/canopy-bridge", isDirectory: true)
        return copyBridgeMod(from: sourceRoot, to: destRoot) ? destRoot.path : nil
    }

    /// Copies `bridgeModFiles` with their permission bits, so `bin/canopyctl`
    /// stays executable. Bits that differ are set even when the content is
    /// unchanged, since older copies are 0644. A failed chmod is only logged.
    nonisolated static func copyBridgeMod(from sourceRoot: URL, to destRoot: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)
            for relative in bridgeModFiles {
                let src = sourceRoot.appendingPathComponent(relative)
                let dst = destRoot.appendingPathComponent(relative)
                guard fm.fileExists(atPath: src.path) else {
                    logger.error("[bridge] missing source file \(relative, privacy: .public)")
                    return false
                }
                let body = try Data(contentsOf: src)
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? Data(contentsOf: dst)) != body {
                    try body.write(to: dst, options: .atomic)
                }
                if let mode = try fm.attributesOfItem(atPath: src.path)[.posixPermissions] as? Int,
                   ((try? fm.attributesOfItem(atPath: dst.path))?[.posixPermissions] as? Int) != mode {
                    do {
                        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dst.path)
                    } catch {
                        logger.error("[bridge] could not set mode \(String(mode, radix: 8), privacy: .public) on \(relative, privacy: .public): \(String(describing: error), privacy: .public)")
                    }
                }
            }
            return true
        } catch {
            logger.error("[bridge] install failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Where a local session's CLI starts, when it should not start in its workspace.
    ///
    /// A session started inside a linked worktree is stranded once the worktree
    /// is removed: its transcript is filed under the worktree's project folder
    /// and nothing moves it. One that starts in the main checkout and ENTERS the
    /// worktree (EnterWorktree, called by the canopy-bridge mod) can leave with
    /// ExitWorktree, which moves the transcript back to the checkout's folder —
    /// measured against CLI 2.1.287, across a resume, and with the worktree
    /// outside the repository. So a fresh session in a worktree gets this.
    ///
    /// Never for a resume: the CLI restores the worktree from the transcript by
    /// itself, and a session that was started inside the worktree has no
    /// checkout state to restore, so moving its CLI would move the session.
    nonisolated static func worktreeEntry(
        worktree: URL, mainCheckout: URL?, resumesTranscript: Bool
    ) -> (cliDirectory: URL, worktree: URL)? {
        guard !resumesTranscript, let mainCheckout,
              mainCheckout.standardizedFileURL.path != worktree.standardizedFileURL.path
        else { return nil }
        return (mainCheckout, worktree)
    }

    /// `bridge` first, then the inherited dirs without another copy of it.
    nonisolated static func pluginDirs(prepending bridge: String, to inherited: String?) -> String {
        let rest = (inherited ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != bridge }
        return ([bridge] + rest).joined(separator: ":")
    }

    nonisolated static func bridgeModSourceURL() -> URL? {
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("canopy-bridge", isDirectory: true),
              FileManager.default.fileExists(atPath: bundled.appendingPathComponent("hooks/register.ts").path)
        else { return nil }
        return bundled
    }

    /// Parses a canopy-bridge `system`/`ui_log` frame into context numbers.
    /// Returns non-nil only for `v: 1` payloads; tokens/window are kept only
    /// when present and strictly positive.
    nonisolated static func bridgeContextMeasure(_ ioMsg: [String: Any]) -> (tokens: Int?, window: Int?)? {
        guard isBridgeFrame(ioMsg),
              let text = ioMsg["text"] as? String,
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["v"] as? Int == 1,
              let context = obj["context"] as? [String: Any]
        else { return nil }
        func positiveInt(_ value: Any?) -> Int? {
            let n: Int?
            if let i = value as? Int { n = i }
            else if let d = value as? Double { n = Int(exactly: d) }
            else { n = nil }
            guard let n, n > 0 else { return nil }
            return n
        }
        return (tokens: positiveInt(context["tokens"]), window: positiveInt(context["window"]))
    }

    /// The spawn folder was removed elsewhere after the session left it (#295):
    /// if the transcript is filed in an existing main checkout, move there.
    /// Run at turn end and on a mirror attach, since an idle session sees no turn.
    private func checkForRemovedFolder() {
        let dir = workingDirectory
        guard remoteHost == nil, checkoutAfterRemoval == nil,
              !FileManager.default.fileExists(atPath: dir.path) else { return }
        let logPath = sessionJSONLPath()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let effective = Self.effectiveVCSDirectory(jsonlPath: logPath, workingDirectory: dir)
            guard GitWorktree.isMainCheckout(effective) else { return }
            let checkout = URL(fileURLWithPath: GitWorktree.realPath(of: effective))
            DispatchQueue.main.async {
                guard let self, self.checkoutAfterRemoval == nil else { return }
                logger.notice("[worktree] the session's folder was removed elsewhere; moving it to the checkout")
                self.checkoutAfterRemoval = checkout
                self.moveToCheckoutWhenQuiet()
            }
        }
    }

    /// The move restarts this shim, so it waits for a moment with nothing to lose:
    /// a prompt typed right after the turn, or a queued phone reply, would die
    /// with it. Busy → the latch stays and the next `result` tries again.
    private func moveToCheckoutWhenQuiet() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let checkout = self.checkoutAfterRemoval else { return }
            if let reason = self.restartLosesWork {
                logger.notice("[worktree] removed; waiting to move (\(reason, privacy: .public))")
                return
            }
            self.checkoutAfterRemoval = nil
            logger.notice("[worktree] removed; moving the session to the checkout")
            NotificationCenter.default.post(
                name: Self.worktreeRemovedNotification, object: self,
                userInfo: [Self.checkoutKey: checkout])
        }
    }

    /// Why this session cannot move to `path`, or nil.
    func moveRefusal(to path: String) async -> String? {
        let directory = workingDirectory
        let logPath = sessionJSONLPath()
        let inWorktree = remoteHost == nil ? await Task.detached {
            SessionMove.isInWorktree(jsonlPath: logPath, workingDirectory: directory)
        }.value : false
        return SessionMove.refusal(isRemote: remoteHost != nil, isInWorktree: inWorktree, path: path) {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// Usually asked from inside a turn, so it waits for the turn to end. False while
    /// another move is under way: replacing it could drop one the CLI has made.
    func requestMove(to path: String) -> Bool {
        if pendingMove?.isUnderWay == true { return false }
        // A newer request replaces one carried across a restart.
        carriedMovePath = nil
        pendingMove = SessionMove.Latch(path: path)
        moveWhenQuiet()
        return true
    }

    /// The folder of a move not finished yet, for the daemon to carry across a restart.
    var pendingMovePath: String? { pendingMove?.path ?? carriedMovePath }

    /// Background commands and Monitors the CLI still runs; a move waits for every one to end.
    var backgroundTaskCount: Int { pendingBackgroundTaskIds.count }

    /// A move the previous daemon was still waiting on (`SessionMove.CarriedMoves`). Asked at the
    /// CLI's `init`, since `set_cwd` needs a running CLI; it then waits for that turn to end.
    private func askCarriedMoveAgain() {
        guard let path = carriedMovePath else { return }
        carriedMovePath = nil
        guard pendingMove == nil else { return }
        logger.notice("[move] asking again for a move the restart interrupted")
        _ = requestMove(to: path)
    }

    /// `set_cwd` and the restart both wait for a moment with nothing to lose, as
    /// `moveToCheckoutWhenQuiet` does. While `restartLosesWork` holds, the next `result`
    /// or a cleared background task tries again.
    private func moveWhenQuiet(after delay: TimeInterval = 1) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingMove != nil else { return }
            let blocker = self.restartLosesWork
            guard let action = self.pendingMove?.whenQuiet(blocker: blocker) else {
                if let blocker { logger.notice("[move] waiting (\(blocker, privacy: .public))") }
                return
            }
            self.perform(action)
        }
    }

    private func handleMoveResult(_ msg: [String: Any]) {
        guard let id = pendingMove?.id, msg["requestId"] as? String == id else {
            logger.error("[move] dropped an answer for a move no longer pending: \(String(describing: msg["error"] ?? msg["response"] ?? ""), privacy: .public)")
            return
        }
        let reply = (msg["error"] as? String).map { SessionMove.CLIReply.cliError($0) }
            ?? SessionMove.parseReply(msg["response"] as? [String: Any] ?? [:])
        let here = GitWorktree.realPath(of: workingDirectory)
        let isHere: (String) -> Bool = { GitWorktree.realPath(of: URL(fileURLWithPath: $0)) == here }
        guard let action = pendingMove?.answered(reply, isCurrentFolder: isHere) else { return }
        perform(action)
    }

    private func perform(_ action: SessionMove.Action) {
        guard let move = pendingMove else { return }
        switch action {
        case .send(let requestId, let path, let trustedDirectory):
            var message: [String: Any] = ["type": "set_cwd", "requestId": requestId, "path": path]
            if let trustedDirectory { message["trustedDirectory"] = trustedDirectory }
            logger.notice("[move] asking the CLI to move \(requestId, privacy: .public) to \(path, privacy: .public)")
            sendToShim(message)
        case .record(let directory):
            // Recorded now, so a restart for any other reason also starts there.
            NotificationCenter.default.post(name: Self.sessionMovedNotification, object: self,
                                            userInfo: [Self.movedToKey: directory])
            moveWhenQuiet()
        case .restart:
            pendingMove = nil
            NotificationCenter.default.post(name: Self.sessionMoveRestartNotification, object: self)
        case .askTrust(let directory, let trustRoot):
            askMoveTrust(moveId: move.id, directory: directory, trustRoot: trustRoot)
        case .wait(let delay):
            if move.busyRetries > 0, delay > 0 {
                logger.notice("[move] the CLI is busy; retry \(move.busyRetries, privacy: .public)")
            }
            moveWhenQuiet(after: delay)
        case .fail(let reason):
            failMove(reason)
        case .done:
            pendingMove = nil
            logger.notice("[move] nothing to move")
        }
    }

    /// Asked on this Mac's screen and of every Mac viewing the session over TCP when it is
    /// asked (`trustViewers`), so a move asked for from a mirror pane can be approved where
    /// that person is sitting. The first answer settles it (`SessionMove.TrustRace`).
    private func askMoveTrust(moveId: String, directory: String, trustRoot: String?) {
        let title = boundSession?.title ?? "This session"
        let requestId = "canopy-move-trust-\(UUID().uuidString.lowercased())"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard case .ask(let prompt) = SessionMove.checkTrust(directory: directory, trustRoot: trustRoot,
                                                                 sessionTitle: title) else {
                DispatchQueue.main.async { self?.settleMoveTrust(moveId: moveId, .accepted) }
                return
            }
            let hostAlert = SessionMove.HostTrustAlert(prompt)
            // Queued before the host's answer below, so the race exists when that answer lands.
            DispatchQueue.main.async {
                self?.offerMoveTrust(moveId: moveId, requestId: requestId, prompt: prompt, hostAlert: hostAlert)
            }
            let answer = hostAlert?.wait() ?? .couldNotAsk
            DispatchQueue.main.async { self?.hostAnsweredMoveTrust(requestId: requestId, answer) }
        }
    }

    /// Mac clients that attached over TCP with the mirror password. Never the local socket:
    /// any process of this user can open it, the session's own Bash included.
    static func trustViewers(_ sinks: [any MirrorSink]) -> [any MirrorSink] {
        sinks.filter { $0.acceptsUI && !$0.isLocalClient }
    }

    private var viewerTrustClients: [any MirrorSink] { Self.trustViewers(mirrors.values.compactMap(\.sink)) }

    private func offerMoveTrust(moveId: String, requestId: String, prompt: SessionMove.TrustPrompt,
                                hostAlert: SessionMove.HostTrustAlert?) {
        guard pendingMove?.id == moveId else {
            hostAlert?.cancel()
            return
        }
        endMoveTrust()
        let viewers = viewerTrustClients
        moveTrust = (moveId, SessionMove.TrustRace(requestId: requestId, viewers: Set(viewers.map(ObjectIdentifier.init))),
                     hostAlert)
        let message = SessionMove.viewerTrustMessage(prompt)
        viewers.forEach {
            $0.deliverUI(.alert(requestId: requestId, message: message, detail: "", severity: "warning",
                                buttons: SessionMove.viewerTrustButtons))
        }
        logger.notice("[move] asking about the folder here and on \(viewers.count, privacy: .public) viewing Mac(s)")
        // Ends the race when no host alert does.
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionMove.trustTimeout) { [weak self] in
            guard let self, self.moveTrust?.race.requestId == requestId else { return }
            self.settleMoveTrust(moveId: moveId, .unanswered)
        }
    }

    private func hostAnsweredMoveTrust(requestId: String, _ answer: SessionMove.TrustAnswer) {
        guard let moveId = moveTrust?.moveId, moveTrust?.race.requestId == requestId else { return }
        guard let settled = moveTrust?.race.hostAnswered(answer) else {
            logger.notice("[move] no alert on this Mac; waiting for a viewing Mac")
            return
        }
        settleMoveTrust(moveId: moveId, settled)
    }

    /// True when `answer` was for the move's trust question, settled or not.
    private func receiveMoveTrustAnswer(_ answer: MirrorUIAnswer, from sink: any MirrorSink) -> Bool {
        guard let trust = moveTrust else { return false }
        switch trust.race.viewerAnswered(requestId: answer.requestId, button: answer.button, from: ObjectIdentifier(sink)) {
        case .notThisRace:
            return false
        case .wrongClient:
            logger.error("[move] trust answer ignored: from a client it did not go to")
        case .settle(let settled):
            logger.notice("[move] a viewing Mac answered the trust question")
            settleMoveTrust(moveId: trust.moveId, settled)
        }
        return true
    }

    private func moveTrustViewerLeft(_ key: ObjectIdentifier) {
        guard let moveId = moveTrust?.moveId, let settled = moveTrust?.race.viewerLeft(key) else { return }
        settleMoveTrust(moveId: moveId, settled)
    }

    /// Takes every alert of the trust question off its screen.
    private func endMoveTrust() {
        guard let trust = moveTrust else { return }
        moveTrust = nil
        trust.hostAlert?.cancel()
        for key in trust.race.viewers {
            mirrors[key]?.sink?.deliverUI(.dismissAlert(requestId: trust.race.requestId))
        }
    }

    private func settleMoveTrust(moveId: String, _ answer: SessionMove.TrustAnswer) {
        if moveTrust?.moveId == moveId { endMoveTrust() }
        guard pendingMove?.id == moveId else {
            logger.error("[move] a trust answer arrived for a move no longer pending")
            return
        }
        guard let action = pendingMove?.trustAnswered(answer) else { return }
        perform(action)
    }

    private func failMove(_ reason: String) {
        pendingMove = nil
        let title = boundSession?.title ?? "The session"
        SessionMove.notifyFailure(sessionTitle: title, reason: reason)
        // The host's notice is on a screen a mirror pane's viewer may not be at.
        viewerTrustClients.forEach { $0.deliverUI(.errorBanner("“\(title)” was not moved: \(reason)")) }
    }

    /// `upgradeBlocker`'s own-session half: what a restart now would drop.
    private var restartLosesWork: String? {
        if reaperInputs.isBusy { return "a turn, question or background task is running" }
        if keepAliveInFlight { return "a keep-alive refresh is in flight" }
        if phoneReplyInFlight || !queuedPhoneReplies.isEmpty { return "a phone reply is waiting" }
        return nil
    }

    /// The canopy-bridge mod's report of entering or leaving a worktree, whether
    /// the session is where it should be (`ok`), and the checkout it left to
    /// when it left ahead of a removal.
    nonisolated static func bridgeWorktreeNote(_ ioMsg: [String: Any]) -> (note: String, ok: Bool, checkout: String?)? {
        guard isBridgeFrame(ioMsg),
              let data = (ioMsg["text"] as? String)?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["v"] as? Int == 1,
              let note = obj["worktree"] as? String
        else { return nil }
        return (note, obj["ok"] as? Bool ?? false, obj["checkout"] as? String)
    }

    /// The Slack gate's report on the turn reading a Slack reply.
    enum SlackNote: Equatable {
        /// The gate is loaded; sent at session start.
        case ready
        /// Layer 1's verdict; the gate sends it once, as the reply is submitted.
        case classified(String)
        /// A tool layer 2 refused.
        case denied(String)
        /// The gate's record could not be read or written.
        case failed(String)
    }

    nonisolated static func bridgeSlackNote(_ ioMsg: [String: Any]) -> SlackNote? {
        guard isBridgeFrame(ioMsg),
              let data = (ioMsg["text"] as? String)?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["v"] as? Int == 1,
              let slack = obj["slack"] as? [String: Any]
        else { return nil }
        if slack["ready"] as? Bool == true { return .ready }
        if let kind = slack["kind"] as? String { return .classified(kind) }
        if let tool = slack["denied"] as? String { return .denied(tool) }
        if let why = slack["failed"] as? String { return .failed(why) }
        return nil
    }

    /// Posted with the shim as `object` and the checkout URL under `checkoutKey`
    /// when a turn ends with this session's worktree removed, after the mod left
    /// it or elsewhere. `SessionStore` moves the session there.
    static let worktreeRemovedNotification = Notification.Name("ShimProcess.worktreeRemoved")
    static let checkoutKey = "checkout"
    /// Posted with the shim as `object` and the folder under `movedToKey` as soon as the CLI
    /// has moved: `SessionStore` records it. `sessionMoveRestartNotification` follows once a
    /// restart would lose nothing.
    static let sessionMovedNotification = Notification.Name("ShimProcess.sessionMoved")
    static let sessionMoveRestartNotification = Notification.Name("ShimProcess.sessionMoveRestart")
    static let movedToKey = "movedTo"

    /// True for any canopy-bridge `ui_log`, including ones whose text is garbage.
    nonisolated static func isBridgeFrame(_ ioMsg: [String: Any]) -> Bool {
        ioMsg["type"] as? String == "system"
            && ioMsg["subtype"] as? String == "ui_log"
            && ioMsg["plugin"] as? String == "canopy-bridge"
    }

    nonisolated static func findShimPath() -> String? {
        // 1. Bundle resources (production — after Task 13 bundles vscode-shim)
        if let bundled = Bundle.main.path(forResource: "index", ofType: "js", inDirectory: "vscode-shim") {
            return bundled
        }

        // 2. Development fallback: navigate from this source file to Resources/vscode-shim/
        let sourceFile = URL(fileURLWithPath: #filePath)
        let projectRoot = sourceFile
            .deletingLastPathComponent()   // Sources/Canopy/
            .deletingLastPathComponent()   // Sources/
            .deletingLastPathComponent()   // project root
        let devPath = projectRoot.appendingPathComponent("Resources/vscode-shim/index.js").path
        if FileManager.default.fileExists(atPath: devPath) {
            logger.info("Using development shim: \(devPath, privacy: .public)")
            return devPath
        }

        return nil
    }

    private static func findWrapperPath() -> String? {
        if let bundled = Bundle.main.path(forResource: "ssh-claude-wrapper", ofType: "sh") {
            return bundled
        }
        // Development fallback
        let sourceFile = URL(fileURLWithPath: #filePath)
        let projectRoot = sourceFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let devPath = projectRoot.appendingPathComponent("Resources/ssh-claude-wrapper.sh").path
        if FileManager.default.fileExists(atPath: devPath) {
            return devPath
        }
        return nil
    }

    // MARK: - stdout NDJSON Parsing

    /// Called from the stdout readabilityHandler thread. Accumulates data and
    /// extracts complete NDJSON lines, dispatching parsed messages to the main thread.
    private func handleStdoutData(_ data: Data) {
        let started = stdoutLines.pendingSince ?? Date()
        let lines = stdoutLines.append(data)
        for lineData in lines {
            // No closure literal here: this runs off the main thread inside a @MainActor-inferred class (see CLAUDE.md).
            guard !NDJSONLineAssembler.isBlank(lineData) else { continue }

            guard let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = msg["type"] as? String
            else {
                let preview = String(data: lineData.prefix(200), encoding: .utf8) ?? "<binary>"
                logger.warning("Failed to parse shim NDJSON: \(preview, privacy: .public)")
                continue
            }

            if lineData.count > 1_000_000 {
                logger.notice("[stdout] \(lineData.count, privacy: .public)-byte line assembled and parsed in \(String(format: "%.3f", Date().timeIntervalSince(started)), privacy: .public)s")
            }
            logger.debug("[stdout] type=\(type, privacy: .public)")

            DispatchQueue.main.async { [weak self] in
                self?.handleShimMessage(type: type, msg: msg)
            }
        }
    }

    // MARK: - Message Handling

    private func handleShimMessage(type: String, msg: [String: Any]) {
        switch type {
        case "ready":
            isReady = true
            logger.info("Shim ready, flushing \(self.pendingMessages.count) pending messages")
            for pending in pendingMessages {
                writeToStdin(pending)
            }
            pendingMessages.removeAll()
            // No `webview_look` before `ready` (no html, or the shim's 5 s wait
            // ran out): settle classic so the page is not left blank.
            if !panelLookSettled { publishPanelLook(.classic) }

        case "webview_look":
            publishPanelLook((msg["look"] as? String) == WebViewLook.new.rawValue ? .new : .classic)

        case "reload_window":
            reloadWindowForExtension()

        case "set_cwd_result":
            handleMoveResult(msg)

        case "webview_message":
            guard var innerMessage = msg["message"] as? [String: Any] else {
                logger.warning("webview_message with no 'message' field")
                return
            }
            let innerType = (innerMessage["type"] as? String) ?? "?"
            logger.debug("[stdout→webview] type=\(innerType, privacy: .public)")
            // First, so no later path forwards a bridge line to the webview.
            do {
                let nested: [String: Any]
                if innerMessage["type"] as? String == "from-extension",
                   let inner = innerMessage["message"] as? [String: Any]
                {
                    nested = inner
                } else {
                    nested = innerMessage
                }
                if nested["type"] as? String == "io_message",
                   let frame = nested["message"] as? [String: Any],
                   Self.isBridgeFrame(frame)
                {
                    if let measure = Self.bridgeContextMeasure(frame) {
                        if let window = measure.window {
                            if !contextMaxFromBridge {
                                contextMaxFromBridge = true
                                logger.notice("[bridge] context window from the CLI")
                            }
                            statusBarData?.contextMax = window
                            UserDefaults.standard.set(window, forKey: Self.contextMaxKey(workingDirectory))
                        }
                    } else if let report = Self.bridgeWorktreeNote(frame) {
                        if !report.ok {
                            logger.error("[worktree] \(report.note, privacy: .public)")
                        } else {
                            logger.notice("[worktree] \(report.note, privacy: .public)")
                        }
                        if let checkout = report.checkout, !checkout.isEmpty {
                            checkoutAfterRemoval = URL(fileURLWithPath: checkout)
                        }
                    } else if let note = Self.bridgeSlackNote(frame) {
                        switch note {
                        case .ready:
                            slackGateReady = true
                        case .classified(let kind):
                            logger.notice("[slack] \(self.keepAliveLogLabel, privacy: .public): reply classified \(kind, privacy: .public)")
                        case .denied(let tool):
                            logger.notice("[slack] \(self.keepAliveLogLabel, privacy: .public): denied \(tool, privacy: .public)")
                        case .failed(let why):
                            logger.error("[slack] \(self.keepAliveLogLabel, privacy: .public): gate record \(why, privacy: .public)")
                        }
                    } else {
                        logger.warning("[bridge] ui_log text failed to parse")
                    }
                    return
                }
                // Not mid-turn: restarting now would kill the removal itself.
                if checkoutAfterRemoval != nil,
                   nested["type"] as? String == "io_message",
                   (nested["message"] as? [String: Any])?["type"] as? String == "result"
                {
                    if FileManager.default.fileExists(atPath: workingDirectory.path) {
                        checkoutAfterRemoval = nil
                        logger.notice("[worktree] the turn ended with the worktree still there; staying")
                    } else {
                        moveToCheckoutWhenQuiet()
                    }
                }
                if pendingMove != nil,
                   nested["type"] as? String == "io_message",
                   (nested["message"] as? [String: Any])?["type"] as? String == "result"
                {
                    moveWhenQuiet()
                }
            }
            // Ahead of the keep-alive split on purpose: a refresh's own
            // `assistant` frame is the freshest evidence of which window the
            // API is granting, and this tracker writes only to the gate and
            // the log.
            trackCacheWindow(innerMessage)
            if consumeKeepAliveTraffic(innerMessage) {
                // The webview still gets it (reshaped); only the trackers
                // are skipped. Reasons on `consumeKeepAliveTraffic`. Nothing
                // in the probe pins this forwarding — it is measured on
                // device only.
                if let forwarded = Self.keepAliveFrameForWebView(innerMessage) {
                    sendToWebView(forwarded)
                }
                return
            }
            innerMessage = Self.strippingReplayArtifacts(innerMessage)
            innerMessage = patchAuthIfNeeded(innerMessage)
            innerMessage = MicrophoneAfterUpdate.patching(innerMessage, isPending: MicrophoneAfterUpdate.isPending)
            // Same `from-extension` unwrap as `patchAuthIfNeeded`.
            let frame = (innerMessage["type"] as? String == "from-extension"
                ? innerMessage["message"] as? [String: Any] : innerMessage) ?? [:]
            if frame["type"] as? String == "response",
               let resp = frame["response"] as? [String: Any],
               resp["type"] as? String == "init_response"
            {
                cachedInitResponse = resp
                logger.notice("[mirror] init_response cached")
                headlessInitInFlight = false
                let parked = initsAwaitingHeadlessResponse
                initsAwaitingHeadlessResponse.removeAll()
                for entry in parked {
                    if let sink = mirrors[entry.mirror]?.sink { answerInitFromCache(resp, requestId: entry.requestId, to: sink) }
                }
            }
            if frame["type"] as? String == "close_channel",
               let closed = frame["channelId"] as? String, closed == channelId
            {
                liveChannelOpen = false
                logger.notice("[mirror] live channel \(closed, privacy: .public) closed by the extension")
            }
            trackWorkingState(innerMessage)
            trackPermissionState(stdoutMessage: msg)
            // A pane-less session's only id report once it has run a turn; no webview sends one.
            if activeSessionId == nil, let sid = Self.sessionIdFromInit(frame) { adoptReportedSessionId(sid) }
            if Self.sessionIdFromInit(frame) != nil { askCarriedMoveAgain() }
            extractStatusData(innerMessage)
            extractTitle(innerMessage)
            extractRawUsage(innerMessage)
            publishSessionEvents(innerMessage)
            if Self.isCanopyOwnedResponse(innerMessage) {
                return
            }
            sendToWebView(innerMessage)

        case "show_document":
            if let content = msg["content"] as? String {
                let fileName = msg["fileName"] as? String ?? "output"
                if webView == nil {
                    if let client = uiClient(for: nil) {
                        client.deliverUI(.showContent(title: fileName, content: MirrorUIFrame.inlineContent(content),
                                                      startLine: nil, endLine: nil))
                    } else {
                        logger.notice("show_document dropped: no webview and no Mac client")
                    }
                } else {
                    ContentViewer.show(content: content, title: fileName, in: webView)
                }
            }

        case "show_notification":
            handleNotification(msg)

        case "open_url":
            if let urlStr = msg["url"] as? String, let url = URL(string: urlStr) {
                if ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let target = mcpAuthURLTarget {
                    logger.notice("open_url: MCP auth page sent to the Mac that asked")
                    MirrorFileSender.sendURL(urlStr, to: target)
                } else {
                    NSWorkspace.shared.open(url)
                }
            }

        case "open_terminal":
            openTerminal(msg)

        case "log":
            let level = msg["level"] as? String ?? "info"
            let message = msg["msg"] as? String ?? ""
            logger.info("[shim:\(level, privacy: .public)] \(message, privacy: .public)")

        case "error":
            let message = msg["message"] as? String ?? "Unknown error"
            let stack = msg["stack"] as? String
            logger.error("Shim error: \(message, privacy: .public)")
            if let stack { logger.error("Stack: \(stack, privacy: .public)") }
            // Park it on the session so the launcher can say why after the pane
            // is gone. Logging alone is what made issue #193 invisible: the shim
            // reported this accurately and nothing on screen ever read it.
            boundSession?.lastFatalError = message

        default:
            logger.info("Unknown shim message: \(type, privacy: .public)")
        }
    }

    // MARK: - Host Events

    private func handleNotification(_ msg: [String: Any]) {
        guard let message = msg["message"] as? String,
              let requestId = msg["requestId"] as? String
        else {
            logger.warning("Malformed notification from shim: missing message or requestId")
            return
        }

        let severity = msg["severity"] as? String ?? "info"
        let detail = msg["detail"] as? String ?? ""
        let buttons = msg["buttons"] as? [String] ?? []

        if webView == nil {
            // Never a modal in the daemon: it would stop every session. No Mac to ask means Dismiss.
            guard let client = uiClient(for: nil) else {
                logger.notice("alert dismissed, no Mac client to ask (\(severity, privacy: .public)): \(message, privacy: .private)")
                sendNotificationResponse(requestId, button: nil)
                return
            }
            pendingAlerts.record(requestId: requestId, client: ObjectIdentifier(client), buttons: buttons)
            client.deliverUI(.alert(requestId: requestId, message: message, detail: detail,
                                    severity: severity, buttons: buttons))
            return
        }

        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        switch severity {
        case "error": alert.alertStyle = .critical
        case "warning": alert.alertStyle = .warning
        default: alert.alertStyle = .informational
        }
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        alert.addButton(withTitle: "Dismiss")

        let buttonValue: Any = MirrorUIAlert.button(response: alert.runModal().rawValue, buttons: buttons) ?? NSNull()

        sendToShim([
            "type": "notification_response",
            "requestId": requestId,
            "buttonValue": buttonValue,
        ])
    }

    /// Claude Code's temp root. `CLAUDE_CODE_TMPDIR` can move it; that override is not followed.
    static let claudeTempRoot = "/tmp/claude-\(getuid())"

    /// The folder Claude Code makes for a project under its temp root: the project path with
    /// every character but an ASCII letter or digit turned into `-`.
    static func claudeProjectFolderName(_ dir: String) -> String {
        String(String.UnicodeScalarView(dir.unicodeScalars.map {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) ? $0 : "-"
        }))
    }

    /// Whether a link may open `path` because Claude wrote it under its temp root — a screenshot
    /// it saved in its scratchpad and then Read. Only a regular file, only in the folder of one
    /// of `projectDirs`, and only when `root` is a real directory this user owns that no one else
    /// can write: `/tmp` is world-writable, so another account could plant the name first.
    static func isClaudeTempFileAllowed(path: String, projectDirs: [String], root: String = claudeTempRoot) -> Bool {
        guard projectDirs.contains(where: { GitWorktree.isUnder(root + "/" + claudeProjectFolderName($0), path) })
        else { return false }
        var rootStat = stat()
        guard lstat(root, &rootStat) == 0, rootStat.st_mode & S_IFMT == S_IFDIR,
              rootStat.st_uid == getuid(), rootStat.st_mode & 0o022 == 0
        else { return false }
        var fileStat = stat()
        return lstat(path, &fileStat) == 0 && fileStat.st_mode & S_IFMT == S_IFREG
    }

    /// What `handleOpenFile` may do with one path.
    ///
    /// `edit` is the user's editor (the same route as `open_user_settings_file`).
    /// `false` is the ordinary open: ContentViewer, or whatever `openExternal` already asked for.
    enum OpenFileAccess: Equatable {
        case allow(edit: Bool)
        case refuse
    }

    /// The working directory, plus its git top level when that is a different folder.
    /// A session opened in a subfolder still has its project settings at the repository root.
    static func staysLocalProjectRoots(of workingDirectory: URL) -> [String] {
        var roots = [workingDirectory.path]
        if let top = GitWorktree.topLevel(of: workingDirectory)?.path, !roots.contains(top) {
            roots.append(top)
        }
        return roots
    }

    /// `open_file` with `staysLocal: true` (CC 2.1.335).
    ///
    /// Measured on the 2.1.335 bundle: the webview sets the flag only in
    /// `openLocalFile`, and the only caller is `openBrokenSettingsFile` — the
    /// "Open file" link on a settings-parse banner. `CLAUDE.md` is a different
    /// request, `open_memory_file`. The host's `memoryFileOpenRefusal` returns
    /// null for every path in that build, so the extension does not itself
    /// limit the flag to memory files. Canopy does: the request's `realpath`
    /// must be a regular file and one of `staysLocalClaudeFiles`. Any other
    /// `staysLocal` path is refused, including a file the repository allowlist
    /// would have opened, and every path in a remote session.
    ///
    /// `staysLocal` false does not look at the path: `repoAllowed` is the
    /// existing allowlist (`isOpenFileAllowed`, or true when the caller is
    /// `handleOpenUserSettingsFile` and computed the path itself).
    static func openFileAccess(
        staysLocal: Bool,
        filePath: String,
        projectRoots: [String],
        accountConfigDir: String?,
        inheritedConfigDir: String?,
        home: String,
        isRemote: Bool = false,
        repoAllowed: Bool
    ) -> OpenFileAccess {
        guard staysLocal else { return repoAllowed ? .allow(edit: false) : .refuse }
        // The banner sends an absolute path; a relative one is refused.
        guard !isRemote, filePath.hasPrefix("/"), !filePath.contains("\0"),
              let requested = realOpenPath(filePath)
        else { return .refuse }
        var fileStat = stat()
        guard lstat(requested, &fileStat) == 0, fileStat.st_mode & S_IFMT == S_IFREG,
              staysLocalClaudeFiles(projectRoots: projectRoots, accountConfigDir: accountConfigDir,
                                    inheritedConfigDir: inheritedConfigDir, home: home).contains(requested)
        else { return .refuse }
        return .allow(edit: true)
    }

    /// `realpath` after removing `..` lexically; nil when the path does not exist.
    private static func realOpenPath(_ path: String) -> String? {
        guard let resolved = realpath(URL(fileURLWithPath: path).standardizedFileURL.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func staysLocalClaudeFiles(
        projectRoots: [String],
        accountConfigDir: String?,
        inheritedConfigDir: String?,
        home: String
    ) -> Set<String> {
        var files: Set<String> = []
        let configDir = claudeUserConfigDir(accountConfigDir: accountConfigDir,
                                             inherited: inheritedConfigDir, home: home)
        // The user's own settings.json may be a symlink. A repository's may not: only its `.claude`
        // folder is resolved, so a committed link to an app or a key matches nothing.
        if configDir.hasPrefix("/"), let file = realOpenPath(
            URL(fileURLWithPath: configDir, isDirectory: true).appendingPathComponent("settings.json").path) {
            files.insert(file)
        }
        for root in projectRoots where root.hasPrefix("/") {
            guard let dir = realOpenPath(URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(".claude", isDirectory: true).path) else { continue }
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            files.insert(url.appendingPathComponent("settings.json").path)
            files.insert(url.appendingPathComponent("settings.local.json").path)
        }
        return files
    }

    /// Whether `handleOpenFile` may open `resolved`; the rule is `GitWorktree.isOpenFileAllowed`
    /// (git only on a miss, and only in the working directory), then, for a local session,
    /// `isClaudeTempFileAllowed` for the working directory and every checkout of its repository
    /// (a session that moved into a worktree keeps writing under the folder it started in).
    private func isOpenFileAllowed(_ resolved: URL) -> Bool {
        let wd = workingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        func allowed(_ checkouts: GitWorktree.Checkouts) -> Bool {
            GitWorktree.isOpenFileAllowed(path: resolved.path, workingDirectory: wd.path, checkouts: checkouts)
        }
        if allowed(.empty) { return true }
        guard remoteHost == nil else { return false }
        if Self.isClaudeTempFileAllowed(path: resolved.path, projectDirs: [wd.path]) { return true }
        let checkouts = GitWorktree.checkouts(for: wd)
        if allowed(checkouts) { return true }
        return Self.isClaudeTempFileAllowed(path: resolved.path,
                                            projectDirs: [checkouts.main].compactMap { $0 } + checkouts.linked)
    }

    /// The directory for `open_user_settings_file`: the extension's `gg()`, i.e. `CLAUDE_CONFIG_DIR`
    /// (the account's wins; empty is absent) or `~/.claude`. Not modelled: the handler's `Fn()` first
    /// prefers a config home moved via `claude auth status`.
    static func claudeUserConfigDir(accountConfigDir: String?, inherited: String?, home: String) -> String {
        if let accountConfigDir, !accountConfigDir.isEmpty { return accountConfigDir }
        if let inherited, !inherited.isEmpty { return inherited }
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".claude").path
    }

    /// Bytes the extension writes when that file is missing. `X9(path, {})`
    /// in 2.1.329 is `JSON.stringify({}, null, 2) + "\n"`, and an empty
    /// object stringifies to `{}`.
    static let emptyClaudeUserSettings = Data("{}\n".utf8)

    /// Creates `settings.json` in `configDir` when nothing is there yet,
    /// creating `configDir` too. An existing file is left byte for byte, and
    /// so is a symlink, dangling or not: an account dir's `settings.json` is
    /// often a link to the default login's, and replacing it would split them.
    static func ensureClaudeUserSettingsFile(in configDir: String, fileManager: FileManager = .default) -> URL {
        let file = URL(fileURLWithPath: configDir, isDirectory: true).appendingPathComponent("settings.json")
        if fileManager.fileExists(atPath: file.path) { return file }
        if (try? fileManager.destinationOfSymbolicLink(atPath: file.path)) != nil { return file }
        do {
            try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: file.path),
               (try? fileManager.destinationOfSymbolicLink(atPath: file.path)) == nil {
                try Self.emptyClaudeUserSettings.write(to: file, options: .atomic)
            }
        } catch {
            logger.error("ensureClaudeUserSettingsFile: \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        return file
    }

    /// True when this request belongs to a mirror client that is not this Mac.
    /// That click must not open a file on the host's screen.
    private func clickIsOnAnotherMachine(_ requestId: String?) -> Bool {
        guard let requestId, case .mirror(let key)? = requestOwners[requestId] else { return false }
        return mirrors[key]?.sink?.isLocalClient != true
    }

    /// The held-message notice's link. Handled here, like `open_file`, so a mirror's click lands on the
    /// Mac that clicked (`show_document` has no request id). The path is computed here, never taken from
    /// the webview. A click on this Mac opens the default editor (the notice asks for an edit; ContentViewer
    /// is read-only); another Mac's click keeps `open_file`'s routing to that Mac.
    private func handleOpenUserSettingsFile(requestId: String?) {
        let dir = Self.claudeUserConfigDir(
            accountConfigDir: claudeAccount?.configDir,
            inherited: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
            home: FileManager.default.homeDirectoryForCurrentUser.path)
        let file = Self.ensureClaudeUserSettingsFile(in: dir)
        let clickedElsewhere = clickIsOnAnotherMachine(requestId)
        logger.notice("open_user_settings_file: \(file.path, privacy: .public) remote=\(clickedElsewhere, privacy: .public)")
        handleOpenFile(
            ["filePath": file.path, "openExternal": !clickedElsewhere],
            requestId: requestId,
            responseType: "open_user_settings_file_response",
            enforcingAllowlist: false)
    }

    /// Handle open_file request from webview. By default shows the file in ContentViewer
    /// instead of forwarding to extension (which triggers file:// navigation → WebContent crash).
    /// When `openExternal` is true (Cmd-click, or the settings link on this Mac), opens in the macOS default app.
    /// `staysLocal: true` is the broken-settings "Open file" link; `openFileAccess` decides it.
    ///
    /// `responseType` and `enforcingAllowlist: false` are for `handleOpenUserSettingsFile` only.
    private func handleOpenFile(
        _ request: [String: Any],
        requestId: String?,
        responseType: String = "open_file_response",
        enforcingAllowlist: Bool = true
    ) {
        let location = request["location"] as? [String: Any]
        var openExternal = request["openExternal"] as? Bool == true

        // Extract file path: CC extension sends filePath at top level of the request,
        // location sub-dict may contain uri/line/col for positioning.
        var rawPath = request["filePath"] as? String
            ?? request["uri"] as? String
            ?? location?["uri"] as? String
            ?? location?["filePath"] as? String
            ?? location?["path"] as? String
            ?? location?["file"] as? String
        if let s = rawPath, s.hasPrefix("file://") {
            rawPath = URL(string: s)?.path ?? String(s.dropFirst(7))
        }

        if let filePath = rawPath {
            let url: URL
            if filePath.hasPrefix("/") {
                url = URL(fileURLWithPath: filePath)
            } else {
                url = workingDirectory.appendingPathComponent(filePath)
            }
            // Resolve symlinks and, unless told not to, ensure the file is in this session's repository.
            // `staysLocal` is judged on the raw path: `openFileAccess` resolves `..` and symlinks itself.
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            let staysLocal = request["staysLocal"] as? Bool == true
            let repoAllowed = !staysLocal && (!enforcingAllowlist || isOpenFileAllowed(resolved))
            let access = Self.openFileAccess(
                staysLocal: staysLocal,
                filePath: filePath,
                projectRoots: staysLocal && remoteHost == nil && filePath.hasPrefix("/")
                    ? Self.staysLocalProjectRoots(of: workingDirectory) : [],
                accountConfigDir: claudeAccount?.configDir,
                inheritedConfigDir: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
                home: FileManager.default.homeDirectoryForCurrentUser.path,
                isRemote: remoteHost != nil,
                repoAllowed: repoAllowed)
            var editingClaudeFile = false
            switch access {
            case .refuse:
                let reason = staysLocal ? "staysLocal refused" : "path traversal blocked"
                logger.warning("handleOpenFile: \(reason, privacy: .public): \(resolved.path, privacy: .public)")
                if let requestId {
                    sendToWebView([
                        "type": "response",
                        "requestId": requestId,
                        "response": ["type": responseType] as [String: Any],
                    ] as [String: Any])
                }
                return
            case .allow(let edit):
                editingClaudeFile = edit
                if edit, !clickIsOnAnotherMachine(requestId) { openExternal = true }
            }
            if FileManager.default.fileExists(atPath: resolved.path) {
                // The daemon has no ContentViewer of its own: a text file goes to the Mac that asked.
                // Anything else, a phone's click, or a file too big for one line takes the ways below.
                if webView == nil, !openExternal, let client = uiClient(for: requestId, fallback: false),
                   let size = (try? resolved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                   size <= MirrorUIFrame.maxInlineContentBytes,
                   let content = try? String(contentsOf: resolved, encoding: .utf8) {
                    client.deliverUI(.showContent(title: resolved.lastPathComponent, content: content,
                                                  startLine: location?["startLine"] as? Int, endLine: location?["endLine"] as? Int))
                    if let requestId {
                        sendToWebView([
                            "type": "response",
                            "requestId": requestId,
                            "response": ["type": responseType] as [String: Any],
                        ] as [String: Any])
                    }
                    return
                }
                // A mirror forwards its webview's `open_file` here verbatim,
                // so without this the click lands on THIS screen — Preview on
                // the host, ContentViewer in the host's own window. Ship it
                // to the watcher instead; the script's own fallback is this
                // branch's old behaviour.
                if let requestId, case .mirror(let key)? = requestOwners[requestId],
                   let sink = mirrors[key]?.sink, sink.acceptsClickedFiles, !sink.isLocalClient
                {
                    logger.notice("handleOpenFile: shipping to the client that clicked")
                    if !MirrorFileSender.send(path: resolved.path, to: sink) {
                        NSWorkspace.shared.open(resolved)
                    }
                    sendToWebView([
                        "type": "response",
                        "requestId": requestId,
                        "response": ["type": responseType] as [String: Any],
                    ] as [String: Any])
                    return
                }
                if openExternal {
                    let why = editingClaudeFile ? "staysLocal" : "Cmd-click"
                    logger.info("handleOpenFile: opening externally (\(why, privacy: .public)): \(resolved.path, privacy: .public)")
                    if !NSWorkspace.shared.open(resolved) {
                        logger.warning("handleOpenFile: NSWorkspace failed to open: \(resolved.path, privacy: .public)")
                    }
                } else if webView == nil {
                    // The daemon, and no client took it above (a local Mac, or a file over the
                    // inline cap): ContentViewer has nowhere to draw, so open it on this Mac.
                    logger.notice("handleOpenFile: daemon opening on this Mac: \(resolved.lastPathComponent, privacy: .public)")
                    if !NSWorkspace.shared.open(resolved) {
                        logger.warning("handleOpenFile: NSWorkspace failed to open: \(resolved.path, privacy: .public)")
                    }
                } else {
                    do {
                        let content = try String(contentsOf: resolved, encoding: .utf8)
                        let startLine = location?["startLine"] as? Int
                        let endLine = location?["endLine"] as? Int
                        logger.info("handleOpenFile: showing in ContentViewer: \(resolved.lastPathComponent, privacy: .public) line:\(startLine ?? 0, privacy: .public)-\(endLine ?? 0, privacy: .public)")
                        ContentViewer.show(content: content, title: resolved.lastPathComponent, in: webView, startLine: startLine, endLine: endLine)
                    } catch {
                        logger.info("handleOpenFile: not UTF-8 text (\(error.localizedDescription, privacy: .public)), opening externally")
                        if !NSWorkspace.shared.open(resolved) {
                            logger.warning("handleOpenFile: NSWorkspace failed to open: \(resolved.path, privacy: .public)")
                        }
                    }
                }
            } else {
                logger.warning("handleOpenFile: file does not exist: \(resolved.path, privacy: .public)")
            }
        } else {
            logger.warning("handleOpenFile: no file path in location keys: \(location?.keys.sorted().description ?? "nil", privacy: .public)")
        }

        // Send response so the webview doesn't hang waiting (fire-and-forget if no requestId)
        if let requestId {
            sendToWebView([
                "type": "response",
                "requestId": requestId,
                "response": ["type": responseType] as [String: Any],
            ] as [String: Any])
        }
    }

    /// Handle open_content request — show provided content directly in ContentViewer.
    private func handleOpenContent(_ request: [String: Any], requestId: String?) {
        let content = request["content"] as? String ?? ""
        let fileName = request["fileName"] as? String ?? "untitled"
        if webView == nil {
            if let client = uiClient(for: requestId) {
                client.deliverUI(.showContent(title: fileName, content: MirrorUIFrame.inlineContent(content),
                                              startLine: nil, endLine: nil))
            } else {
                logger.notice("open_content dropped: no webview and no Mac client")
            }
        } else {
            ContentViewer.show(content: content, title: fileName, in: webView)
        }

        if let requestId {
            sendToWebView([
                "type": "response",
                "requestId": requestId,
                "response": ["type": "open_content_response", "updatedContent": content] as [String: Any],
            ] as [String: Any])
        }
    }

    /// The shell line Terminal.app runs for an `open_terminal` message.
    ///
    /// A `shellCommand` is the line the shim quoted for a `createTerminal`
    /// that named `shellPath` (auto mode setup); it is run as given. Without
    /// one, the line is an idle `cd` into the session directory.
    ///
    /// Returns nil when `shellCommand` is empty or contains a newline, a
    /// carriage return or a NUL. The line is interpolated into an AppleScript
    /// string, and a break there would run a different script. The shim
    /// refuses those before sending; this is the same check on the wire.
    static func terminalShellLine(shellCommand: String?, sessionDirectory: String) -> String? {
        if let shellCommand {
            if shellCommand.isEmpty
                || shellCommand.contains("\u{0}")
                || shellCommand.contains("\n")
                || shellCommand.contains("\r")
            {
                return nil
            }
            return shellCommand
        }
        return "cd " + shellQuote(sessionDirectory)
    }

    /// For local sessions this runs inside `canopyd`: Terminal opens on that
    /// Mac (given an Automation grant), not on a phone or Mac watching it.
    private func openTerminal(_ msg: [String: Any]) {
        guard let command = Self.terminalShellLine(
            shellCommand: msg["shellCommand"] as? String,
            sessionDirectory: workingDirectory.path)
        else {
            logger.error("open_terminal refused: the shell command was empty or broke across lines")
            return
        }

        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(Self.escapeForAppleScript(command))"
        end tell
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        proc.standardOutput = FileHandle.nullDevice
        // A missing Automation grant for Terminal makes osascript exit 1 with
        // -1743 on stderr, and no window opens. Log it, or the click does
        // nothing and leaves no trace.
        let stderr = Pipe()
        proc.standardError = stderr
        proc.terminationHandler = { process in
            guard process.terminationStatus != 0 else { return }
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let message = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let how = process.terminationReason == .uncaughtSignal ? "killed by signal" : "exited"
            logger.error("open_terminal: osascript \(how, privacy: .public) \(process.terminationStatus, privacy: .public): \(message, privacy: .public)")
        }
        do {
            try proc.run()
        } catch {
            logger.error("Failed to open terminal: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func escapeForAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - Auth State Cache

    /// Intercept messages to inject authStatus from Keychain and override permission settings.
    private func patchAuthIfNeeded(_ message: [String: Any]) -> [String: Any] {
        guard message["type"] as? String == "from-extension",
              var nested = message["message"] as? [String: Any]
        else { return message }

        // Patch update_state: override permission settings. authStatus
        // is the extension's to control here, and injecting keychain auth
        // prevents /login and "Switch Account" from reaching the login screen —
        // so the shipping path never does. The spike branch below is the one
        // exception and pays exactly that price; the rule above it still stands,
        // which is why it is scoped rather than lifted.
        if var request = nested["request"] as? [String: Any],
           request["type"] as? String == "update_state",
           var state = request["state"] as? [String: Any]
        {
            state["initialPermissionMode"] = permissionMode.rawValue
            state["allowDangerouslySkipPermissions"] = CanopySettings.shared.allowDangerouslySkipPermissions
            state["isOnboardingDismissed"] = true

            // SPIKE ONLY. A remote shim cannot read a keychain over SSH, so the
            // extension omits authStatus from every update_state and the
            // webview's `state.authStatus ?? null` wipes the init_response
            // bootstrap — the pane falls to the login screen. The Keychain read
            // here happens locally, in Canopy's GUI process, which is the one
            // context that can do it.
            //
            // Two costs, both real inside spike mode rather than deferred by the
            // scoping. `/login` cannot reach the login screen, because the login
            // flow's own signal is an update_state with authStatus absent —
            // exactly this trigger. And this shows the LOCAL account while the
            // remote CLI authenticates as its own, so two machines on different
            // accounts display the wrong one; a remote logout is overwritten
            // here too, since on this wire it is indistinguishable from "could
            // not read a keychain". The shipping design replaces this with
            // `claude auth status --json` on the remote.
            if Self.spikeRemoteShimEnabled, remoteHost != nil,
               state["authStatus"] == nil || state["authStatus"] is NSNull,
               let keychainAuth = KeychainAuth.readAuthStatus()
            {
                state["authStatus"] = keychainAuth
            }

            request["state"] = state
            nested["request"] = request
            var patchedMessage = message
            patchedMessage["message"] = nested
            return patchedMessage
        }

        // Patch init_response: inject authStatus from Keychain if missing, permission mode, skipPermissions
        if var response = nested["response"] as? [String: Any],
           response["type"] as? String == "init_response",
           var state = response["state"] as? [String: Any]
        {
            logger.info("init_response state from extension: initialPermissionMode=\(state["initialPermissionMode"] as? String ?? "nil", privacy: .public) allowSkip=\(state["allowDangerouslySkipPermissions"] as? Bool ?? false, privacy: .public)")
            // The Keychain read is the default account's; a non-default account must keep its own state.
            if claudeAccount == nil, state["authStatus"] == nil || state["authStatus"] is NSNull {
                if let keychainAuth = KeychainAuth.readAuthStatus() {
                    state["authStatus"] = keychainAuth
                    logger.info("Injected Keychain authStatus into init_response")
                }
            }
            state["initialPermissionMode"] = permissionMode.rawValue
            state["allowDangerouslySkipPermissions"] = CanopySettings.shared.allowDangerouslySkipPermissions
            state["isOnboardingDismissed"] = true
            logger.info("Patched init_response: initialPermissionMode=\(self.permissionMode.rawValue, privacy: .public) allowSkip=true")
            response["state"] = state
            nested["response"] = response
            var patchedMessage = message
            patchedMessage["message"] = nested
            return patchedMessage
        }

        return message
    }

    // MARK: - Shim Communication

    /// Send a message to the shim via stdin. Buffers messages until the shim signals "ready",
    /// except for "webview_ready" which is sent immediately (the shim processes it pre-activation).
    private func sendToShim(_ msg: [String: Any]) {
        if !isReady && msg["type"] as? String != "webview_ready" {
            pendingMessages.append(msg)
            return
        }
        writeToStdin(msg)
    }

    /// What a broken shim stdin is reported as. One constant so the two places
    /// that can record it cannot drift into two different sentences.
    /// `nonisolated` because `ShimProcess` is main-actor by inference from
    /// `WKScriptMessageHandler` — statics included — and this is read from
    /// `writeQueue`. An immutable String needs no isolation.
    nonisolated static let brokenPipeReason =
        "Lost the connection to the session process — it can no longer receive input."

    /// Set from `writeQueue` when a write gets `EPIPE`, read on the main actor
    /// by `handleProcessExit`. Lock-guarded because those are different threads
    /// and the ordering between them is a genuine race, not a formality.
    private let brokenPipeLock = NSLock()
    nonisolated(unsafe) private var storedBrokenPipeReason: String?

    /// First writer wins: a later `EPIPE` says nothing the first did not.
    nonisolated private func recordBrokenPipe(_ reason: String) {
        brokenPipeLock.lock()
        defer { brokenPipeLock.unlock() }
        if storedBrokenPipeReason == nil { storedBrokenPipeReason = reason }
    }

    nonisolated private func recordedBrokenPipeReason() -> String? {
        brokenPipeLock.lock()
        defer { brokenPipeLock.unlock() }
        return storedBrokenPipeReason
    }

    private func writeToStdin(_ msg: [String: Any]) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject: msg)
                guard var str = String(data: data, encoding: .utf8) else {
                    logger.warning("writeToStdin: UTF-8 encode failed for message type: \(msg["type"] as? String ?? "?", privacy: .public)")
                    return
                }
                str += "\n"
                guard let writeData = str.data(using: .utf8) else { return }
                try self.stdinPipe?.fileHandleForWriting.write(contentsOf: writeData)
            } catch {
                // A broken pipe here is not a failed write, it is a dead
                // session: the shim's stdin has no reader left, so nothing sent
                // from this process will ever arrive again. Before the
                // `F_SETNOSIGPIPE` guard in `start()` this case did not reach a
                // catch at all — it killed the app — so the silence it leaves
                // behind is new, and this is what makes the silence legible.
                //
                // The discriminator is measured, and without it this branch
                // would fire on the ORDINARY close path: `stop()` closes the
                // write end and leaves `stdinPipe` set, so a write already
                // queued behind it still runs. A dead reader throws
                // `NSCocoaErrorDomain` 512 wrapping `NSPOSIXErrorDomain` 32,
                // while that post-close write throws the same 512 with NO
                // underlying error at all.
                let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                guard posix?.domain == NSPOSIXErrorDomain, posix?.code == Int(EPIPE) else {
                    logger.error("Failed to write to shim stdin: \(error.localizedDescription, privacy: .public)")
                    return
                }
                logger.error("Shim stdin is a broken pipe — this session can no longer receive input")
                // Park a reason so the launcher's banner says THIS if the pane
                // closes, instead of falling back to "the session process
                // exited (status N)". Only when nothing better is already
                // there: a shim that sent its own `error` frame before dying
                // described the failure more precisely than this can.
                //
                // Deliberately does NOT close the pane or raise an overlay.
                // Reacting visibly to a write failure is a behaviour change
                // with its own blast radius, and it is a separate decision from
                // making the failure diagnosable.
                //
                // Recorded under a lock as well as assigned on main, because
                // this write and `handleProcessExit` are the SAME event — a
                // shim dying raises both — so the two main-queue callbacks
                // race on every occurrence rather than rarely. If the exit
                // wins, `Detail`'s crash closure reads `lastFatalError` before
                // the assignment below runs and reports the generic exit
                // status; `handleProcessExit` consults the recording first for
                // exactly that reason. The assignment still matters on its own
                // for the case where the shim closed its stdin and stayed
                // alive, where no exit is coming at all.
                self.recordBrokenPipe(Self.brokenPipeReason)
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.boundSession?.lastFatalError == nil else { return }
                        self.boundSession?.lastFatalError = Self.brokenPipeReason
                    }
                }
            }
        }
    }

    /// `allowed_warning` → `allowed` for the 5-hour and weekly windows the sidebar
    /// shows: the extension keeps dismissals per webview, so N panes showed N copies.
    /// `allowed` (not a drop) lets the extension clear a banner already up. Applied
    /// in `sendToWebView`, after the trackers have read the original frame.
    nonisolated static func quietingRateLimitWarning(_ message: [String: Any]) -> [String: Any] {
        guard message["type"] as? String == "from-extension",
              var nested = message["message"] as? [String: Any],
              nested["type"] as? String == "io_message",
              var io = nested["message"] as? [String: Any],
              io["type"] as? String == "rate_limit_event",
              var info = io["rate_limit_info"] as? [String: Any],
              info["status"] as? String == "allowed_warning",
              let type = info["rateLimitType"] as? String,
              type == "five_hour" || type == "seven_day"
        else { return message }
        info["status"] = "allowed"
        io["rate_limit_info"] = info
        nested["message"] = io
        var out = message
        out["message"] = nested
        return out
    }

    /// The CLI frame inside a `from-extension` `io_message` payload.
    nonisolated static func ioMessage(in payload: [String: Any]) -> [String: Any]? {
        guard let nested = payload["message"] as? [String: Any], nested["type"] as? String == "io_message" else { return nil }
        return nested["message"] as? [String: Any]
    }

    /// `ReplayImages`, on the answer to a `get_session_request` for `sessionId`; any
    /// other payload unchanged. Nothing for an SSH session, whose transcript is on
    /// the other machine.
    private func restoringReadImages(_ payload: [String: Any], sessionId: String?) -> [String: Any] {
        guard let sessionId, remoteHost == nil,
              var inner = payload["message"] as? [String: Any], var response = inner["response"] as? [String: Any],
              let messages = response["messages"] as? [[String: Any]] else { return payload }
        let wanted = ReplayImages.strippedReads(messages)
        guard !wanted.isEmpty else { return payload }
        let path = sessionId == activeSessionId ? sessionJSONLPath()
            : Self.jsonlPath(sessionId: sessionId, workingDirectory: workingDirectory)
        guard let path else {
            logger.notice("replay images: no transcript for \(sessionId, privacy: .public)")
            return payload
        }
        let transcript: Data
        do {
            transcript = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        } catch {
            logger.error("replay images: transcript unreadable: \(error.localizedDescription, privacy: .public)")
            return payload
        }
        let started = Date()
        let images = ReplayImages.images(for: wanted, in: transcript)
        logger.notice("replay images: restored \(images.count, privacy: .public) of \(wanted.count, privacy: .public) from \(transcript.count, privacy: .public) bytes in \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
        guard !images.isEmpty else { return payload }
        response["messages"] = ReplayImages.restoring(messages, images: images)
        inner["response"] = response
        var restored = payload
        restored["message"] = inner
        return restored
    }

    private func sendToWebView(_ message: Any) {
        guard let dict = message as? [String: Any] else {
            logger.warning("sendToWebView: message is not a dictionary: \(String(describing: type(of: message)), privacy: .public)")
            return
        }

        // Extension sends two formats:
        //   Unsolicited: {type:"from-extension", message:{...}} — already wrapped
        //   Responses:   {type:"response", requestId:"...", ...} — needs wrapping
        // VSCode internally wraps ALL extension→webview messages in {type:"from-extension"}.
        var payload: [String: Any] = dict["type"] as? String == "from-extension"
            ? dict
            : ["type": "from-extension", "message": dict] as [String: Any]

        if let inner = payload["message"] as? [String: Any] {
            if inner["type"] as? String == "request",
               let requestId = inner["requestId"] as? String,
               let kind = (inner["request"] as? [String: Any])?["type"] as? String,
               kind == "tool_permission_request" || kind == "user_dialog_request" {
                outstandingDialogRequests[requestId] = payload
            } else if inner["type"] as? String == "cancel_request", let target = inner["targetRequestId"] as? String {
                outstandingDialogRequests[target] = nil
            } else if let kind = Self.launchStateKind(inner) {
                launchStateRequests[kind] = payload
            }
        }

        if let inner = payload["message"] as? [String: Any], inner["type"] as? String == "response",
           let requestId = inner["requestId"] as? String,
           openingReplayIds.remove(requestId) != nil || requestId.hasPrefix(Self.mirrorPrefetchPrefix),
           let messages = (inner["response"] as? [String: Any])?["messages"] as? [[String: Any]]
        {
            syncTodo(replayed: messages)
        }

        let replaySession = ((payload["message"] as? [String: Any])?["requestId"] as? String).flatMap {
            replaySessionIds.removeValue(forKey: $0)
                ?? ($0.hasPrefix(Self.mirrorPrefetchPrefix) ? activeSessionId ?? resumeSessionId : nil)
        }

        // A response goes only to the webview that asked. Broadcasting it
        // makes every other webview log `No handler for response`; the
        // extension does the same for a stray second `response` from a
        // mirror, which is the one duplication this routing does not close.
        if let inner = payload["message"] as? [String: Any],
           inner["type"] as? String == "response",
           let requestId = inner["requestId"] as? String,
           let owner = requestOwners.removeValue(forKey: requestId)
        {
            remoteMcpAuthRequests[requestId] = nil
            switch owner {
            case .primary:
                if let webView {
                    post(Self.retargeted(restoringReadImages(payload, sessionId: replaySession), from: channelId, to: primaryOwnChannel), to: webView)
                }
            case .mirror(let key):
                if let target = mirrors[key]?.sink {
                    var payload = addingBoundSessionIfMissing(payload)
                    if Self.takesRemoteMcpAuth(target) { payload = Self.patchingMcpAuthForRemoteClient(payload) }
                    let shaped: [String: Any]
                    if let connection = target as? MirrorConnection {
                        let session = boundSession?.resumeId ?? ""
                        var replay = Self.trimmingReplayForMirror(payload, keepUserTurns: Self.replayTurnLimit(isMacClient: connection.isMacClient))
                        // After the trim, so only the turns this client gets are looked up.
                        replay = restoringReadImages(replay, sessionId: replaySession)
                        if Self.defersReplayImages(isMacClient: connection.isMacClient, fetchesImages: connection.fetchesImages) {
                            replay = Self.deferringReadImagesForMirror(replay) { id, source in
                                MirrorImageStore.put(key: MirrorImageStore.key(sessionId: session, image: id), source: source)
                            }
                        }
                        replay = Self.slimmingReplayForMirror(replay, shrinkImage: Self.shrinkMirrorImage)
                        shaped = Self.fittingReplay(replay, client: connection.isMacClient ? "a Mac client" : "a phone")
                    } else {
                        // The in-process mirror window is a plain webview on this Mac: no wire to save, no asset handler.
                        shaped = Self.fittingReplay(restoringReadImages(payload, sessionId: replaySession), maxTurns: Self.mirrorReplayUserTurns, client: "a mirror window")
                    }
                    post(Self.retargeted(shaped, from: channelId, to: mirrors[key]?.channelId), to: target)
                } else {
                    logger.warning("[mirror] response \(requestId, privacy: .public) for a detached mirror dropped")
                }
            }
            if Self.changesAppliedSettings(inner) { announceSettingsChange(except: owner) }
            return
        }

        if let inner = payload["message"] as? [String: Any],
           inner["type"] as? String == "response",
           (inner["requestId"] as? String)?.hasPrefix(Self.mirrorPrefetchPrefix) == true
        {
            // Its mirror detached while the extension was reading; broadcasting would hand the
            // primary webview and every other mirror a replay meant for one phone, untrimmed.
            logger.notice("[mirror] prefetched replay for a detached mirror dropped")
            return
        }

        payload = restoringReadImages(payload, sessionId: replaySession)
        // Before the guard, so the filter has seen the launch when a mirror attaches later.
        let mirrorsReceive = Self.ioMessage(in: payload).map { mirrorSubagentFilter.observe($0) } ?? true
        // Before the guard: a headless session with its phone gone is exactly when the ring must keep recording.
        // A frame mirrors do not receive stays out of the ring, or a phone's resume would replay it.
        let stamped = stampedForResume(payload, buffer: mirrorsReceive)
        guard webView != nil || !mirrors.isEmpty else {
            // A session started for a mirror (`SessionStore.startHeadlessSession`)
            // has no page here by design, and its CLI keeps talking after the
            // mirror leaves; one error per frame would flood the archive.
            if boundSession == nil || boundSession?.webView != nil { logger.error("sendToWebView: webView is nil!") }
            return
        }
        // A phone shows one session and has no Usage section, so it keeps the warning.
        let quieted = Self.quietingRateLimitWarning(stamped)
        if let webView { post(Self.retargeted(quieted, from: channelId, to: primaryOwnChannel), to: webView) }
        var stale: [ObjectIdentifier] = []
        for (key, mirror) in mirrors {
            guard let target = mirror.sink else { stale.append(key); continue }
            let isPhone = (target as? MirrorConnection)?.isMacClient == false
            guard mirrorsReceive else { continue }
            post(Self.retargeted(isPhone ? stamped : quieted, from: channelId, to: mirror.channelId), to: target)
        }
        for key in stale { mirrors[key] = nil }
        if !stale.isEmpty {
            if mirrors.isEmpty { requestOwners.removeAll() }
            remoteMcpAuthRequests = remoteMcpAuthRequests.filter { mirrors[$0.value] != nil }
        }
    }

    /// One payload into one client. `payload` must already be in the
    /// `from-extension` envelope. The WKWebView case does the
    /// `window.postMessage`; a remote sink writes it to its socket.
    private func post(_ payload: [String: Any], to target: any MirrorSink) {
        target.deliver(payload)
    }

    /// How much of a replayed conversation a phone receives: the last N turns the user typed.
    /// Measured 2026-09-14: a 38 MB transcript replayed 4.7 MB and took ~3.7 s to parse and draw on an iPhone.
    static let mirrorReplayUserTurns = 10
    /// The same for a Mac mirror pane, which got the whole transcript until 2026-09-25, all of it across the origin's uplink.
    static let mirrorMacReplayUserTurns = 50

    nonisolated static func replayTurnLimit(isMacClient: Bool) -> Int {
        isMacClient ? mirrorMacReplayUserTurns : mirrorReplayUserTurns
    }
    /// The largest replay a client's line buffer will accept, with headroom under the 16 MiB line limit
    /// both `NDJSONLineBuffer` and the phone's `LineBuffer` (Canopy-Mobile #59) enforce.
    static let mirrorReplayMaxBytes = 12 << 20
    /// The request id prefix the mirror server uses when it fetches a replay on a phone's behalf.
    static let mirrorPrefetchPrefix = "canopy-prefetch-"

    /// Replace the base64 images of `Read` tool results in a `get_session` replay with a `canopy-asset` URL the remote client fetches only when the thumbnail scrolls into view.
    ///
    /// Only `Read` results: the extension draws nothing for them, so the one consumer is `ImagePreviewScript`'s thumbnail. Measured 2026-09-14: images were 78% of a 30-turn replay.
    static func deferringReadImagesForMirror(_ message: [String: Any], logging: Bool = true, store: (String, [String: Any]) -> Void) -> [String: Any] {
        func locate(_ container: [String: Any]) -> [[String: Any]]? {
            (container["response"] as? [String: Any])?["messages"] as? [[String: Any]]
        }
        let wrapped = message["type"] as? String == "from-extension"
        let inner = wrapped ? (message["message"] as? [String: Any] ?? [:]) : message
        guard let messages = locate(inner) else { return message }

        var readIds = Set<String>()
        for entry in messages where entry["type"] as? String == "assistant" {
            for block in ((entry["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            where block["type"] as? String == "tool_use" && block["name"] as? String == "Read" {
                if let id = block["id"] as? String { readIds.insert(id) }
            }
        }
        guard !readIds.isEmpty else { return message }

        var deferred = 0
        var saved = 0
        var rewritten = messages
        for (index, entry) in messages.enumerated() where entry["type"] as? String == "user" {
            guard var body = entry["message"] as? [String: Any], var content = body["content"] as? [[String: Any]] else { continue }
            var changed = false
            for (blockIndex, block) in content.enumerated()
            where block["type"] as? String == "tool_result" && readIds.contains(block["tool_use_id"] as? String ?? "") {
                guard var items = block["content"] as? [[String: Any]] else { continue }
                for (itemIndex, item) in items.enumerated() where item["type"] as? String == "image" {
                    guard let source = item["source"] as? [String: Any], source["type"] as? String == "base64",
                          let data = source["data"] as? String
                    else { continue }
                    let id = SHA256.hash(data: Data(data.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
                    store(id, source)
                    var replacement = item
                    replacement["source"] = ["type": "url", "url": "\(MirrorConnection.assetScheme)://ext/img/\(id)"]
                    items[itemIndex] = replacement
                    deferred += 1
                    saved += data.utf8.count
                    changed = true
                }
                var updatedBlock = block
                updatedBlock["content"] = items
                content[blockIndex] = updatedBlock
            }
            if changed {
                body["content"] = content
                var updated = entry
                updated["message"] = body
                rewritten[index] = updated
            }
        }
        guard deferred > 0 else { return message }
        if logging {
            logger.notice("[mirror] replay images deferred: \(deferred, privacy: .public), \(saved, privacy: .public) bytes not sent")
        }
        var response = inner["response"] as? [String: Any] ?? [:]
        response["messages"] = rewritten
        var updatedInner = inner
        updatedInner["response"] = response
        if !wrapped { return updatedInner }
        var updated = message
        updated["message"] = updatedInner
        return updated
    }

    /// Whether a remote client's replay carries `canopy-asset` URLs in place of Read images. A phone always
    /// fetches them; a Mac only once its attach says it can (`"images": true`), since an older one
    /// has no scheme handler and would draw nothing.
    ///
    /// Measured 2026-09-25 on a Mac pane of a studio session: a 10.8 MB replay went out as 7.5 MB of Brotli,
    /// because base64 images barely compress, and took 15 s on studio's uplink.
    nonisolated static func defersReplayImages(isMacClient: Bool, fetchesImages: Bool) -> Bool {
        !isMacClient || fetchesImages
    }

    /// The long edge a replayed inline image is re-encoded to for a remote client: the API's own long-edge cap.
    static let mirrorInlineImageMaxPixelSize = 1568

    /// A base64 image larger than `mirrorInlineImageMaxPixelSize` re-encoded as JPEG at that size, with any
    /// transparency flattened onto white (the webview's background); nil when it is not larger or does not shrink.
    ///
    /// The size gate is read off the header, so an image that would not shrink costs nothing: measured 2026-09-25,
    /// re-encoding costs 3-38 ms each on the main actor, and images at or under the limit barely shrank.
    nonisolated static func shrinkMirrorImage(base64: String) -> String? {
        guard let bytes = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) > mirrorInlineImageMaxPixelSize,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: mirrorInlineImageMaxPixelSize,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary),
              let context = CGContext(data: nil, width: thumbnail.width, height: thumbnail.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: thumbnail.width, height: thumbnail.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(thumbnail, in: rect)
        let out = NSMutableData()
        guard let opaque = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, opaque, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), out.length < bytes.count else { return nil }
        return (out as Data).base64EncodedString()
    }

    /// A `get_session` replay with the bytes a remote client cannot use taken out, in either envelope shape:
    ///
    /// - the `signature` of a thinking block whose text is empty. The webview reads a signature only for a block with
    ///   text (extension 2.1.281, `if(!$.thinking?.trim()||!$.signature)return!1`), and an empty-text block is what
    ///   the CLI replays for summarized thinking. Measured 2026-09-25: 634 KB across 316 blocks, incompressible.
    /// - every base64 image still inline, passed through `shrinkImage`. These stay base64 because the extension
    ///   draws nothing for any other source type.
    ///
    /// Returns `message` itself when nothing changed.
    static func slimmingReplayForMirror(_ message: [String: Any], shrinkImage: (String) -> String?) -> [String: Any] {
        func slimImage(_ item: [String: Any]) -> [String: Any]? {
            guard item["type"] as? String == "image", var source = item["source"] as? [String: Any],
                  source["type"] as? String == "base64", let data = source["data"] as? String,
                  let smaller = shrinkImage(data)
            else { return nil }
            source["data"] = smaller
            source["media_type"] = "image/jpeg"
            var updated = item
            updated["source"] = source
            return updated
        }
        func slimBlock(_ block: [String: Any]) -> [String: Any]? {
            switch block["type"] as? String {
            case "thinking":
                guard let signature = block["signature"] as? String, !signature.isEmpty,
                      (block["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return nil }
                var updated = block
                updated["signature"] = ""
                return updated
            case "image":
                return slimImage(block)
            case "tool_result":
                guard var items = block["content"] as? [[String: Any]] else { return nil }
                var changed = false
                for (index, item) in items.enumerated() {
                    if let slim = slimImage(item) { items[index] = slim; changed = true }
                }
                guard changed else { return nil }
                var updated = block
                updated["content"] = items
                return updated
            default:
                return nil
            }
        }
        func slim(_ container: [String: Any]) -> [String: Any]? {
            guard var response = container["response"] as? [String: Any],
                  var messages = response["messages"] as? [[String: Any]]
            else { return nil }
            var changedAny = false
            for (index, entry) in messages.enumerated() {
                guard var body = entry["message"] as? [String: Any], var content = body["content"] as? [[String: Any]] else { continue }
                var changed = false
                for (blockIndex, block) in content.enumerated() {
                    if let slimmed = slimBlock(block) { content[blockIndex] = slimmed; changed = true }
                }
                guard changed else { continue }
                body["content"] = content
                var updated = entry
                updated["message"] = body
                messages[index] = updated
                changedAny = true
            }
            guard changedAny else { return nil }
            response["messages"] = messages
            var updated = container
            updated["response"] = response
            return updated
        }
        if let slimmed = slim(message) { return slimmed }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let slimmed = slim(nested)
        {
            var updated = message
            updated["message"] = slimmed
            return updated
        }
        return message
    }

    /// A `user` entry the human typed, as opposed to the `user` entry that carries tool results back.
    static func isTypedUserTurn(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "user" else { return false }
        if let parent = message["parent_tool_use_id"], !(parent is NSNull) { return false }
        if message["isSidechain"] as? Bool == true || message["isMeta"] as? Bool == true { return false }
        guard let content = (message["message"] as? [String: Any])?["content"] else { return true }
        if content is String { return true }
        guard let blocks = content as? [[String: Any]] else { return true }
        return !blocks.contains { $0["type"] as? String == "tool_result" }
    }

    /// The typed turns of a `get_session` replay, in either envelope shape.
    static func typedTurnCount(in message: [String: Any]) -> Int {
        func count(in container: [String: Any]) -> Int {
            guard let messages = (container["response"] as? [String: Any])?["messages"] as? [[String: Any]] else { return 0 }
            return messages.filter(isTypedUserTurn).count
        }
        if message["type"] as? String == "from-extension", let nested = message["message"] as? [String: Any] {
            return count(in: nested)
        }
        return count(in: message)
    }

    /// `message` trimmed to the most typed turns, at most `maxTurns`, whose replay serializes under `maxBytes`
    /// once `shaped`; emptied when not even one turn fits, since a line over the client's limit would make it cut
    /// the connection, on every reconnect, for as long as the session stays this size.
    ///
    /// `shaped` is what the caller will do to the replay before sending, applied here only to measure: the caller
    /// applies it for real, once, to what this returns. The mirror path shapes first and passes none. The result is
    /// untrimmed when it already fits, so a short session never pays the search.
    static func fittingReplay(
        _ message: [String: Any], maxBytes: Int = mirrorReplayMaxBytes, maxTurns: Int = Int.max, client: String,
        shaped: ([String: Any]) -> [String: Any] = { $0 }
    ) -> [String: Any] {
        func fits(_ candidate: [String: Any]) -> Bool {
            guard let sized = try? JSONSerialization.data(withJSONObject: shaped(candidate)) else { return false }
            return sized.count <= maxBytes
        }
        let count = typedTurnCount(in: message)
        let start = min(count, maxTurns)
        let first = start < count ? trimmingReplayForMirror(message, keepUserTurns: start) : message
        if fits(first) { return first }
        var lo = 1
        // Trimming to every turn still drops what precedes the first one, so `count` is a candidate too.
        var hi = start < count ? start - 1 : start
        var found = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if fits(trimmingReplayForMirror(message, keepUserTurns: mid, logging: false)) {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        if found >= 1 {
            logger.notice("[mirror] replay for \(client, privacy: .public) trimmed to \(found, privacy: .public) turns to fit \(maxBytes, privacy: .public) bytes")
            return trimmingReplayForMirror(message, keepUserTurns: found)
        }
        // Nothing fits: send an empty replay rather than a line the client will cut the connection on.
        logger.error("[mirror] replay for \(client, privacy: .public) exceeds \(maxBytes, privacy: .public) bytes even at one turn; sending it empty")
        return emptyingReplayMessages(message)
    }

    /// The replay with `messages` emptied, the same envelope otherwise.
    static func emptyingReplayMessages(_ message: [String: Any]) -> [String: Any] {
        func empty(_ container: [String: Any]) -> [String: Any]? {
            guard var response = container["response"] as? [String: Any], response["messages"] is [[String: Any]] else { return nil }
            response["messages"] = [[String: Any]]()
            var updated = container
            updated["response"] = response
            return updated
        }
        if let emptied = empty(message) { return emptied }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let emptied = empty(nested)
        {
            var updated = message
            updated["message"] = emptied
            return updated
        }
        return message
    }

    /// Keep only the last `keepUserTurns` typed turns of a `get_session` replay, cutting at a turn boundary so no tool_use loses its tool_result.
    static func trimmingReplayForMirror(_ message: [String: Any], keepUserTurns: Int, logging: Bool = true) -> [String: Any] {
        func trim(_ container: [String: Any]) -> [String: Any]? {
            guard var response = container["response"] as? [String: Any],
                  let messages = response["messages"] as? [[String: Any]]
            else { return nil }
            var seen = 0
            var start = 0
            for index in stride(from: messages.count - 1, through: 0, by: -1) where isTypedUserTurn(messages[index]) {
                seen += 1
                if seen == keepUserTurns { start = index; break }
            }
            guard start > 0 else { return nil }
            if logging {
                logger.notice("[mirror] replay trimmed to the last \(keepUserTurns, privacy: .public) turns: \(messages.count - start, privacy: .public) of \(messages.count, privacy: .public) entries sent")
            }
            response["messages"] = Array(messages[start...])
            var updated = container
            updated["response"] = response
            return updated
        }
        if let trimmed = trim(message) { return trimmed }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let trimmed = trim(nested)
        {
            var updated = message
            updated["message"] = trimmed
            return updated
        }
        return message
    }

    /// `payload` with this shim's own session added to a session list that lacks it (#282).
    /// Not for a remote session: its transcript is on the other machine, and a local file under
    /// the same id would describe the wrong one.
    private func addingBoundSessionIfMissing(_ payload: [String: Any]) -> [String: Any] {
        guard remoteHost == nil, let session = boundSession, !session.resumeId.isEmpty else { return payload }
        return Self.addingSessionIfMissing(payload, id: session.resumeId) { [workingDirectory] in
            guard let path = Self.jsonlPath(sessionId: session.resumeId, workingDirectory: workingDirectory),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let modified = attributes[.modificationDate] as? Date
            else { return nil }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            return Self.sessionListEntry(id: session.resumeId, title: session.title, modified: modified, size: size)
        }
    }

    /// One `list_sessions_response` row, in the fields the webview's session model reads.
    static func sessionListEntry(id: String, title: String, modified: Date, size: Int) -> [String: Any] {
        ["id": id, "summary": title, "lastModified": Int(modified.timeIntervalSince1970 * 1000),
         "fileSize": size, "archived": false]
    }

    /// Appends `entry()` to a wrapped `list_sessions_response` that lacks `id`; any other message is
    /// returned as is, and `entry` runs only on a miss. The extension lists only its spawn cwd's
    /// folder, so a session that moved into a worktree is missing, and a mirror webview opening it
    /// starts a new conversation instead (#282).
    static func addingSessionIfMissing(_ message: [String: Any], id: String,
                                       entry: () -> [String: Any]?) -> [String: Any] {
        guard message["type"] as? String == "from-extension",
              var inner = message["message"] as? [String: Any],
              var response = inner["response"] as? [String: Any],
              response["type"] as? String == "list_sessions_response",
              let sessions = response["sessions"] as? [[String: Any]],
              !sessions.contains(where: { $0["id"] as? String == id }),
              let row = entry()
        else { return message }
        response["sessions"] = sessions + [row]
        inner["response"] = response
        var updated = message
        updated["message"] = inner
        return updated
    }

    /// Apply `strippingRecapArtifacts`, `strippingKeepAliveArtifacts` and
    /// `strippingNoResponseFillers` to a `get_session` response on its way to
    /// the webview, leaving every other message untouched.
    ///
    /// Replay responses arrive both bare and wrapped in `from-extension`
    /// (see `sendToWebView`), so both shapes are handled. Returns the input
    /// unchanged when nothing matches, and skips the rebuild entirely when
    /// no entry was dropped — session replays can be thousands of messages
    /// and this runs on every one of them.
    static func strippingReplayArtifacts(_ message: [String: Any]) -> [String: Any] {
        func strip(_ container: [String: Any]) -> [String: Any]? {
            guard var response = container["response"] as? [String: Any],
                  let messages = response["messages"] as? [[String: Any]]
            else { return nil }
            let filtered = strippingNoResponseFillers(strippingKeepAliveArtifacts(strippingRecapArtifacts(messages)))
            guard filtered.count != messages.count else { return nil }
            logger.notice("replay: dropped \(messages.count - filtered.count, privacy: .public) recap, keep-alive or filler entries")
            response["messages"] = filtered
            var updated = container
            updated["response"] = response
            return updated
        }

        if let stripped = strip(message) { return stripped }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let stripped = strip(nested)
        {
            var updated = message
            updated["message"] = stripped
            return updated
        }
        return message
    }


    /// Drop the keep-alive turns from a replayed conversation.
    ///
    /// **The live swallow is not enough, and believing it was is the gap
    /// this closes.** A keep-alive is a REAL turn, so it lands in the
    /// session JSONL as an ordinary non-meta `user`
    /// record plus a real `assistant` reply. The live reshaping keeps the
    /// screen clean only for the process that injected it; reopen a
    /// session that was kept warm overnight and a dozen
    /// `[Canopy keep-alive] …` / `OK` pairs appear at once. Two reviewers
    /// found this independently, and one noted the docs had contradicted
    /// themselves about the intent — the live path hides them, so replay
    /// hides them too, and `KeepAliveGate.promptText`'s doc has been
    /// corrected to match.
    ///
    /// Only the reply IMMEDIATELY following the prompt is dropped. If the
    /// model ignored the instruction and used a tool, the extra entries
    /// survive: erring toward showing too much is the safe direction, since
    /// the alternative deletes conversation nobody can get back.
    static func strippingKeepAliveArtifacts(_ messages: [[String: Any]]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        result.reserveCapacity(messages.count)
        var previousWasKeepAlive = false

        for message in messages {
            if message["type"] as? String == "user", isKeepAliveEcho(message) {
                previousWasKeepAlive = true
                continue
            }
            if previousWasKeepAlive, message["type"] as? String == "assistant" {
                previousWasKeepAlive = false
                continue
            }
            previousWasKeepAlive = false
            result.append(message)
        }
        return result
    }

    /// Drop the `<synthetic>` "No response requested." reply the CLI writes when
    /// it resumes a session whose last entry is an unanswered user entry, as
    /// every move leaves one. The CLI never streams it, so only a replay shows it.
    static func strippingNoResponseFillers(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.filter { !isNoResponseFiller($0) }
    }

    private static func isNoResponseFiller(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "assistant",
              let inner = message["message"] as? [String: Any],
              inner["model"] as? String == "<synthetic>",
              let blocks = inner["content"] as? [[String: Any]], blocks.count == 1
        else { return false }
        return blocks[0]["text"] as? String == "No response requested."
    }

    /// Drop every `/recap` command and the output after it from a replayed
    /// message list.
    ///
    /// Canopy 3.22.0 and earlier injected `/recap`, and their transcripts hold
    /// it as an ordinary (non-meta) user entry plus a `system` / `local_command`
    /// entry holding the output; reopening such a session would replay both
    /// through `get_session` as a bubble the user never typed.
    ///
    /// Order-aware rather than type-aware: a bare "drop every
    /// `system`/`local_command`" rule would also erase the output of slash
    /// commands the user genuinely ran. Only the entry directly following a
    /// `/recap` command is removed.
    ///
    /// KNOWN COLLATERAL: a `/recap` the user typed is filtered too.
    ///
    /// Consecutive `/recap` entries with no output between them each clear
    /// the pending flag, so a second command cannot orphan the first's
    /// output — the flag tracks "the immediately preceding entry", not "some
    /// earlier entry".
    ///
    /// Pure and static so `_SidebarLogicProbe` can exercise it directly.
    static func strippingRecapArtifacts(_ messages: [[String: Any]]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        result.reserveCapacity(messages.count)
        var previousWasRecapCommand = false

        for message in messages {
            if isRecapCommandEntry(message) {
                previousWasRecapCommand = true
                continue
            }
            if previousWasRecapCommand,
               message["type"] as? String == "system",
               message["subtype"] as? String == "local_command"
            {
                previousWasRecapCommand = false
                continue
            }
            previousWasRecapCommand = false
            result.append(message)
        }
        return result
    }

    /// A replayed transcript entry representing the `/recap` slash command
    /// itself. The CLI stores it as a user message whose text is the
    /// `<command-name>` wrapper rather than the raw "/recap" the webview was
    /// handed; this accepts both forms via `isRecapEcho`, since which one
    /// arrives is an extension implementation detail.
    private static func isRecapCommandEntry(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "user" else { return false }
        return isRecapEcho(message)
    }

    /// True when a `user` io_message carries a `/recap` invocation.
    ///
    /// Matches ANY `/recap` — Canopy's old injection and a user-typed one are
    /// indistinguishable, so this cannot and does not claim to identify
    /// provenance. Only the replay filter uses it.
    ///
    /// Pure and static so `_SidebarLogicProbe` can exercise the shapes
    /// without a live shim. Accepts both the plain slash command and the
    /// `<command-name>` wrapper the CLI expands it into.
    static func isRecapEcho(_ ioMsg: [String: Any]) -> Bool {
        guard let msg = ioMsg["message"] as? [String: Any] else { return false }
        let text: String
        if let content = msg["content"] as? [[String: Any]] {
            text = content
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
        } else if let content = msg["content"] as? String {
            text = content
        } else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Whole-text equality on both forms, never `contains`. A substring
        // match destroys any message that merely QUOTES the wrapper — pasting
        // a transcript excerpt, filing a bug about this feature, reviewing
        // this very file — deleting it from every later replay. The wrapper
        // arrives with the CLI's own indentation between its tags, so compare
        // on the collapsed form rather than trying to reproduce that
        // whitespace exactly.
        if trimmed == Self.recapCommand { return true }
        let collapsed = trimmed
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return collapsed.hasPrefix("<command-name>\(Self.recapCommand)</command-name>")
    }

    /// The slash command Canopy used to inject, which the replay filter matches.
    static let recapCommand = "/recap"

    /// Which record a remote session writes: none (this Mac's) when the host
    /// is signed in as the same account, the email otherwise, and the host
    /// name when the remote account could not be read — an unreadable host
    /// gets its own record rather than polluting this Mac's.
    nonisolated static func rateLimitKey(remoteEmail: String?, localEmail: String?, host: String) -> RateLimitAccount.Key? {
        guard let remoteEmail else { return .host(RateLimitAccount.Key.normalizedHost(host)) }
        if let localEmail, remoteEmail.caseInsensitiveCompare(localEmail) == .orderedSame { return nil }
        return .email(remoteEmail.lowercased())
    }

    /// Request rate limit data from extension (triggers /api/oauth/usage fetch).
    /// Throttled per account — one session on that account sends the request
    /// per interval. Silent while a remote session's account is unresolved;
    /// the resolve hop re-issues the request.
    private func requestUsageUpdate() {
        guard let rateLimitAccount, rateLimitAccount.shouldRequestUpdate() else { return }
        let requestId = "canopy-usage-\(UUID().uuidString.prefix(8))"
        sendToShim([
            "type": "webview_message",
            "message": [
                "type": "request",
                "requestId": requestId,
                "request": [
                    "type": "request_usage_update",
                ] as [String: Any],
            ] as [String: Any],
        ])
        // Also ask the CLI for the RAW usage payload (get_usage). The
        // extension's usage_update transform drops `model_scoped` — the
        // per-model weekly buckets (e.g. "Weekly Fable") that the sidebar
        // Usage section renders. The raw response keeps them. The response
        // is swallowed by isCanopyOwnedResponse so the webview never sees
        // an unmatched requestId. channelId is required (the extension
        // routes get_usage to a per-channel CLI query).
        requestRawUsage()
    }

    private func requestRawUsage() {
        if let channelId {
            sendToShim([
                "type": "webview_message",
                "message": [
                    "type": "request",
                    "channelId": channelId,
                    "requestId": "canopy-getusage-\(UUID().uuidString.prefix(8))",
                    "request": [
                        "type": "get_usage",
                    ] as [String: Any],
                ] as [String: Any],
            ])
        }
    }

    /// Capture the raw get_usage response requested above and feed the
    /// snake_case rate_limits payload (incl. model_scoped) to
    /// SharedRateLimitData. Responses may arrive unwrapped or wrapped in
    /// from-extension, same as titles (see extractTitle).
    private func extractRawUsage(_ message: [String: Any]) {
        func handle(_ response: [String: Any], requestId: String?) {
            guard let requestId, requestId.hasPrefix("canopy-getusage-") else { return }
            // A freshly spawned CLI can answer before its own first usage
            // fetch (seen 13 s ahead of it after an account switch) with no
            // `rate_limits`. Ask the CLI once more; the account's throttle is
            // left alone, so this costs no extra request to the usage endpoint.
            if response["type"] as? String == "get_usage_response",
               let usage = response["usage"] as? [String: Any],
               usage["rate_limits"] == nil, !retriedEmptyUsage {
                retriedEmptyUsage = true
                logger.notice("get_usage had no rate_limits yet; asking again in 15 s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                    self?.requestRawUsage()
                }
                return
            }

            // Past this point the response is OURS, and any shape mismatch
            // means the CLI/extension changed the payload (or answered
            // with an error). These responses are also swallowed before
            // reaching the webview (isCanopyOwnedResponse), so a silent
            // return here would make the per-model usage rows disappear
            // with zero diagnostics anywhere — always log the mismatch.
            guard response["type"] as? String == "get_usage_response",
                  let usage = response["usage"] as? [String: Any],
                  let rateLimits = usage["rate_limits"] as? [String: Any]
            else {
                let respType = (response["type"] as? String) ?? "?"
                let keys = response.keys.sorted().joined(separator: ",")
                logger.warning("get_usage response shape mismatch: type=\(respType, privacy: .public) keys=\(keys, privacy: .public)")
                return
            }
            rateLimitAccount?.updateFromRawUsage(rateLimits)
        }
        if let response = message["response"] as? [String: Any] {
            handle(response, requestId: message["requestId"] as? String)
            return
        }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let response = nested["response"] as? [String: Any]
        {
            handle(response, requestId: nested["requestId"] as? String)
        }
    }

    /// Run title generation for this session, if it is currently warranted.
    ///
    /// Replaces the old route, which asked the extension to have the CLI
    /// generate a title **inside the session**. That could not be fixed by
    /// wording: the session's own `~/.claude/CLAUDE.md` was in the system
    /// prompt, so an output-style persona outranked the counter-instruction
    /// carried in a user turn, and titles came back written in the persona's
    /// voice. `SessionTitleGenerator` runs the CLI with no setting sources
    /// instead, which removes the persona rather than arguing with it.
    ///
    /// Called on every user prompt. The guards, not the call site, decide
    /// whether anything runs.
    private func maybeGenerateTitle() {
        // A launcher title named together with the worktree branch arrives on
        // the first prompt — the one the launcher itself submits — and is
        // adopted instead of generating. Cleared on the session, not on `self`,
        // for `pendingInitialPrompt`'s reconnect reason.
        if let session = boundSession, let settled = session.pendingSettledTitle {
            session.pendingSettledTitle = nil
            if !userOwnsTitle {
                titleIsSettled = true
                applyGeneratedTitle(settled)
                let label = titleLogLabel
                logger.notice("[title] \(label, privacy: .public): settled with the worktree branch")
            }
        }
        let gate = SessionTitleGenerator.TitleGenerationGate(
            userOwnsTitle: userOwnsTitle,
            isRunning: titleGenerationInFlight,
            generationCount: titleGenerationCount,
            prompts: promptHistory,
            isSettled: titleIsSettled
        )
        switch gate.decide() {
        case .doNothing(let reason):
            // The cap running out is the one blocked state a reader would
            // otherwise have to infer from silence: every later prompt takes
            // this path and nothing else records it.
            if reason == .capReached, !didLogTitleBudgetSpent {
                didLogTitleBudgetSpent = true
                // Hoisted: os_log's interpolation is an autoclosure, so reading
                // the property inline would demand an explicit `self`.
                let label = titleLogLabel
                logger.notice("[title] \(label, privacy: .public): generation budget spent")
            }
            return

        case .installFallback:
            // Thin openings ("hi", "continue") describe nothing, and a title
            // generated from one is worse than showing the words the user
            // actually typed.
            installFallbackTitle()
            return

        case .generate:
            break
        }

        titleGenerationInFlight = true
        titleGenerationCount += 1
        SessionTitleGenerator.generate(
            prompts: promptHistory,
            customApi: customApi,
            sessionLabel: titleLogLabel
        ) { [weak self] title in
            guard let self else { return }
            self.titleGenerationInFlight = false
            // The user can rename while a generation is in flight; the rename
            // wins, and the result is dropped rather than applied late.
            guard !self.userOwnsTitle else { return }
            guard let title else {
                self.installFallbackTitle()
                return
            }
            self.applyGeneratedTitle(title)
        }
    }

    /// Short, non-secret session identifier for `[title]` log lines. Canopy
    /// runs up to six panes and the unified log mixes the Debug and Release
    /// builds under one process name, so an unlabelled line names none of them.
    private var titleLogLabel: String {
        String((activeSessionId ?? resumeSessionId ?? "unknown").prefix(8))
    }

    /// Adopt a generated title as this session's own.
    private func applyGeneratedTitle(_ title: String) {
        let truncated = Self.truncatedTitle(title)
        hasGeneratedTitle = true
        generatedSessionTitle = truncated
        updateWindowTitle(truncated)
        if let sid = activeSessionId ?? resumeSessionId {
            // Reported, not discarded: a store that refuses the write leaves a
            // title on screen that is gone at the next launch, and without this
            // line that state is indistinguishable from a working one.
            if !SessionTitleStore.save(title: truncated, forSessionId: sid, settled: titleIsSettled) {
                logger.warning("Generated title not persisted; it will not survive relaunch")
            }
        } else {
            pendingGeneratedTitle = truncated
        }
    }

    /// Show the user's own most recent words as a provisional title.
    ///
    /// Deliberately NOT persisted. `SessionTitleStore` is where a session's
    /// *name* lives, and a fallback is not one — persisting it is how the four
    /// raw-prompt entries in the stored 200 got there ("this is latest
    /// summary. todays.…"). Closed rows lose nothing: `ClaudeSessionHistory`
    /// already derives a label from the first prompt when the store is empty.
    ///
    /// `hasGeneratedTitle` is set even though nothing was generated, and
    /// `generatedSessionTitle` is deliberately left nil. Together they mean
    /// "Canopy owns the title, and has nothing to persist": the extension's
    /// own title stops overwriting the row (both `rename_tab` branches need
    /// one of the two flags to act), while the save path — which writes
    /// `generatedSessionTitle` — has nothing to write. Setting the title here
    /// as well would put the fallback straight back into the store through
    /// that other door.
    private func installFallbackTitle() {
        guard !userOwnsTitle else { return }
        // A real title exists, so a fallback cannot be an improvement. This is
        // also what makes the paragraph above true: without it, a RESUMED
        // session already has `generatedSessionTitle` set by `init`, and
        // `titleIsFallback` is true there by design — so reopening a
        // well-titled session and typing "hi" replaced the row with "hi" while
        // the good title stayed live in `generatedSessionTitle`, and the next
        // `rename_tab` silently reverted the display to it. Two titles at once,
        // and the doc claimed the state could not arise.
        guard generatedSessionTitle == nil else { return }
        guard let text = lastUserMessageText ?? promptHistory.last, !text.isEmpty else { return }
        let truncated = Self.truncatedTitle(text)
        guard truncated != sessionTitle else { return }
        hasGeneratedTitle = true
        installedFallbackTitle = truncated
        updateWindowTitle(truncated)
    }

    /// The fallback `installFallbackTitle` last showed; never sent as a name.
    private var installedFallbackTitle: String?

    /// The session's name for a push (#293): nil while the row shows a fallback.
    private var pushedSessionTitle: String? {
        if let generatedSessionTitle { return generatedSessionTitle }
        return sessionTitle.isEmpty || sessionTitle == installedFallbackTitle ? nil : sessionTitle
    }

    /// Record that a human named this session, so nothing automatic overwrites
    /// it. Called by `SessionStore.commitRename` on the live shim — the store
    /// alone cannot suppress generation, because the decision to regenerate is
    /// made here on every prompt.
    func noteUserRenamed(_ title: String) {
        // Truncated like every other writer. The sheet imposes no length limit,
        // and skipping this let a long rename reach the row, the window title
        // and UserDefaults raw — then `init` truncated it on the next launch,
        // so the session silently changed name between one run and the next.
        let truncated = Self.truncatedTitle(title)
        userOwnsTitle = true
        hasGeneratedTitle = true
        generatedSessionTitle = truncated
        updateWindowTitle(truncated)
    }

    /// Extract session title from extension responses flowing to webview.
    /// Responses are NOT wrapped in from-extension (only unsolicited messages are).
    /// Handled: `rename_tab_response` and `update_session_state_response`.
    /// Format: {type:"response", requestId:"...", response:{type:"...", title:"..."}}
    /// Or wrapped: {type:"from-extension", message:{response:{...}}}
    /// `generate_session_title_response` is deliberately NOT handled — see
    /// `applyTitleFromResponse`.
    private func extractTitle(_ message: [String: Any]) {
        // Try direct response (unwrapped format)
        if let response = message["response"] as? [String: Any] {
            applyTitleFromResponse(response)
            return
        }

        // Try from-extension wrapped format
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           let response = nested["response"] as? [String: Any]
        {
            applyTitleFromResponse(response)
        }
    }

    /// Keep the first prompt (it usually states the session's goal) plus the
    /// most recent `max - 1`. A plain sliding window made long-session titles
    /// drift toward whatever was discussed last.
    static func trimmedPromptHistory(_ history: [String], max: Int = 5) -> [String] {
        guard history.count > max else { return history }
        return [history[0]] + history.suffix(max - 1)
    }

    private static func isCanopyOwnedResponse(_ message: [String: Any]) -> Bool {
        if message["type"] as? String == "response",
           let requestId = message["requestId"] as? String
        {
            return Self.isCanopyOwnedRequestId(requestId)
        }
        if message["type"] as? String == "from-extension",
           let nested = message["message"] as? [String: Any],
           nested["type"] as? String == "response",
           let requestId = nested["requestId"] as? String
        {
            return Self.isCanopyOwnedRequestId(requestId)
        }
        return false
    }

    /// `canopy-title-` is deliberately absent: Canopy no longer mints that id
    /// shape, so matching it could only ever hide someone else's request.
    private static func isCanopyOwnedRequestId(_ requestId: String) -> Bool {
        requestId.hasPrefix("canopy-usage-")
            || requestId.hasPrefix("canopy-getusage-")
    }

    private func applyTitleFromResponse(_ response: [String: Any]) {
        guard let title = response["title"] as? String, !title.isEmpty else { return }
        let truncated = Self.truncatedTitle(title)
        let respType = response["type"] as? String ?? ""

        // `generate_session_title_response` is deliberately NOT handled.
        // Canopy no longer asks the extension to generate titles — it runs
        // `SessionTitleGenerator` out of session instead — so any response of
        // that type belongs to the extension's own internal title, generated
        // inside the session with the user's persona loaded. That is exactly
        // the output this change exists to stop persisting.
        if respType == "rename_tab_response"
            || respType == "update_session_state_response"
        {
            if hasGeneratedTitle {
                if let generatedSessionTitle {
                    updateWindowTitle(generatedSessionTitle)
                }
                logger.debug("Ignored extension title response after Canopy title ownership: \(truncated, privacy: .public)")
                return
            }
            // Always accept native title updates from the extension; they
            // reflect evolving conversation context. Periodic AI title
            // generation runs on its own cadence and overwrites when ready.
            logger.info("Title updated: \(title, privacy: .public)")
            updateWindowTitle(truncated)
        }
    }

    // MARK: - Window Title & Working State

    /// Cut to `SessionTitleGenerator.maxTitleLength`, which is the single
    /// definition of how long a title may be — see it for why the number lives
    /// there and not here.
    static func truncatedTitle(
        _ title: String,
        maxLength: Int = SessionTitleGenerator.maxTitleLength
    ) -> String {
        title.count > maxLength
            ? String(title.prefix(maxLength - 3)) + "..."
            : title
    }

    /// Cut a roster push body to `maxLength`, same ellipsis convention as
    /// `truncatedTitle`. The relay caps a notification body at 3000
    /// characters; this runs first so that cap is never what decides what
    /// the user sees — Canopy's own cut point always wins.
    static func truncatedNotificationBody(_ text: String, maxBytes: Int) -> String {
        // **Bytes, not characters.** APNs caps the whole payload at 4 KB of
        // JSON, and one Japanese character is 3 UTF-8 bytes while an emoji is
        // 4 — so a body inside a 3000-CHARACTER budget can be 12 KB on the
        // wire and APNs drops the notification outright. Cutting on a
        // Character boundary keeps the result valid text; the ellipsis is
        // inside the budget, not added past it.
        guard text.utf8.count > maxBytes else { return text }
        let ellipsis = "..."
        let budget = maxBytes - ellipsis.utf8.count
        guard budget > 0 else { return "" }
        var out = ""
        var used = 0
        for ch in text {
            let n = String(ch).utf8.count
            if used + n > budget { break }
            out.append(ch)
            used += n
        }
        return out + ellipsis
    }

    /// Render a `tool_permission_request`'s `inputs` payload for the asking
    /// push — the tool name alone doesn't say what's being asked, the input
    /// does. **Markdown, not JSON**: the phone renders these bodies as
    /// Markdown, and a compact JSON object of a shell pipeline arrives as one
    /// unbroken line with every newline spelled `\n`, which is unreadable at
    /// phone width (measured on device 2026-09-04). A fenced block keeps the
    /// command's own line breaks and gets a monospaced font for free.
    ///
    /// Empty string on nil/absent/non-encodable input, which the call site
    /// reads as "nothing to show" and falls back to the session title.
    static func renderedToolInput(_ inputs: Any?) -> String {
        guard let dict = inputs as? [String: Any] else {
            // Not an object (or nil): fall back to JSON if it encodes at all,
            // rather than inventing a shape for something unseen.
            guard let inputs,
                  JSONSerialization.isValidJSONObject(inputs),
                  let data = try? JSONSerialization.data(withJSONObject: inputs, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8)
            else { return "" }
            return text
        }
        // `command` is Bash's, and it is the one input people read as code.
        // Everything else keeps sorted-key JSON so one payload still has
        // exactly one rendering.
        if let command = dict["command"] as? String, !command.isEmpty {
            var out = "```sh\n" + command + "\n```"
            if let description = dict["description"] as? String, !description.isEmpty {
                out += "\n\n" + description
            }
            return out
        }
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict,
                                                     options: [.sortedKeys, .prettyPrinted]),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return "```json\n" + text + "\n```"
    }

    static let pendingRequestInputMaxBytes = 4000
    static let pendingRequestRawMaxBytes = 16_384

    /// One outstanding request as `pending_requests` reports it; the same rendering the phone's push uses.
    static func pendingRequestWire(requestId: String, toolName: String, inputs: Any?) -> [String: Any] {
        let isQuestion = toolName == "AskUserQuestion"
        var wire: [String: Any] = [
            "requestId": requestId,
            "toolName": toolName,
            "kind": isQuestion ? "question" : "permission",
            "input": truncatedNotificationBody(renderedToolInput(inputs), maxBytes: pendingRequestInputMaxBytes),
        ]
        if isQuestion, let choices = askChoices(from: inputs) { wire["choices"] = choices }
        // The tool's own input, structured; omitted when it is not JSON or too large to send whole.
        if let inputs, JSONSerialization.isValidJSONObject(inputs),
           let data = try? JSONSerialization.data(withJSONObject: inputs),
           data.count <= pendingRequestRawMaxBytes {
            wire["inputRaw"] = inputs
        }
        return wire
    }

    /// Outstanding permission and AskUserQuestion requests, sorted by requestId only so repeated calls agree; not arrival order.
    func pendingRequestsWire() -> [[String: Any]] {
        pendingPermissionRequestIds.sorted().map { id in
            Self.pendingRequestWire(requestId: id, toolName: pendingPermissionRequestToolNames[id] ?? "",
                                    inputs: pendingPermissionRequestInputs[id])
        }
    }

    private func updateWindowTitle(_ title: String) {
        sessionTitle = title
        // Sidebar shell: SwiftUI's `.navigationTitle` on Detail and the
        // sidebar row both read `OpenSession.title`. Without this assignment
        // generated / renamed titles would only live in our private
        // `sessionTitle` and never reach the UI.
        boundSession?.title = title
    }

    /// Watch host→webview messages for `tool_permission_request` (start) and
    /// `cancel_request` (extension-initiated abort) so the sidebar's
    /// raised-hand icon mirrors the user's actual asking state. Pair-only
    /// matching against `response` lives in `trackPermissionResponse`.
    private func trackPermissionState(stdoutMessage message: [String: Any]) {
        guard message["type"] as? String == "webview_message",
              let outer = message["message"] as? [String: Any]
        else { return }
        // Extension may wrap host→webview requests in `from-extension`.
        // Peel one layer if present.
        let inner: [String: Any]
        if outer["type"] as? String == "from-extension",
           let unwrapped = outer["message"] as? [String: Any] {
            inner = unwrapped
        } else {
            inner = outer
        }

        let innerType = inner["type"] as? String

        if innerType == "request",
           let requestId = inner["requestId"] as? String,
           let request = inner["request"] as? [String: Any],
           request["type"] as? String == "tool_permission_request"
        {
            let isNewPermissionRequest = pendingPermissionRequestIds.insert(requestId).inserted
            if isNewPermissionRequest {
                lastSessionActivityAt = Date()
                SleepGuard.reevaluateActive()
            }
            pendingPermissionRequestInputs[requestId] = request["inputs"]
            pendingPermissionRequestToolNames[requestId] = request["toolName"] as? String ?? ""
            // The CLI computes the rule that "always allow" would write, and
            // the extension's own webview just hands it straight back — it
            // constructs its request object as
            // `new ni(channelId, toolName, inputs, suggestions)` and its
            // Allow-Always button calls `accept(inputs, suggestions)` (read
            // out of webview/index.js at 2.1.90). So Canopy never composes a
            // permission rule of its own; it echoes the one the CLI proposed,
            // which is the whole reason this is safe to answer from a phone.
            pendingPermissionRequestSuggestions[requestId] = request["suggestions"] as? [Any]
            let toolName = request["toolName"] as? String ?? ""
            if toolName == "AskUserQuestion" {
                pendingAskUserQuestionRequestIds.insert(requestId)
            }
            if isNewPermissionRequest {
                pendingPermissionRequestOrder.append(requestId)
                // Capped like `pending_requests`: the event outlives the request it describes.
                let rendered = Self.renderedToolInput(request["inputs"])
                ControlEventLog.shared.record(toolName == "AskUserQuestion" ? .asking : .permission,
                                              session: boundSession, state: controlStateWire, requestId: requestId,
                                              toolName: toolName, text: rendered.isEmpty ? nil : rendered,
                                              textMaxBytes: Self.pendingRequestInputMaxBytes)
            }
            // A raised hand is the one state where the notification is worth
            // more than the roster row: it is the only state that cannot
            // resolve itself. Gated on the insert actually inserting a NEW id,
            // not on the message merely arriving — a redelivered requestId
            // (extension resend, reconnect replay) must still update set
            // membership every time this runs, but must not buzz the phone a
            // second time for a hand that was already raised.
            if isNewPermissionRequest, let session = boundSession {
                // The tool's input is what makes this worth reading over the
                // plain "a session is waiting" — falls back to the session
                // title when there's nothing to render (no inputs, or an
                // object JSONSerialization can't encode), same fallback the
                // old body used unconditionally.
                let rendered = Self.renderedToolInput(request["inputs"])
                let requestSummary = rendered.isEmpty
                    ? (sessionTitle.isEmpty ? "A session is waiting" : sessionTitle)
                    : Self.truncatedNotificationBody(rendered, maxBytes: 2000)
                let hasRules = !(pendingPermissionRequestSuggestions[requestId] ?? []).isEmpty
                RosterNotifier.post(kind: .asking,
                                    sessionId: session.id.uuidString,
                                    resumeId: session.resumeId,
                                    title: toolName.isEmpty ? "Canopy — needs you" : "Canopy — \(toolName)",
                                    body: requestSummary,
                                    bodyFull: rendered.isEmpty ? nil : rendered,
                                    requestId: requestId,
                                    allowAlways: hasRules,
                                    answerable: toolName != "AskUserQuestion",
                                    choices: toolName == "AskUserQuestion"
                                        ? Self.askChoices(from: request["inputs"])
                                        : nil,
                                    sessionTitle: pushedSessionTitle)
            }
            refreshAskingState()
            return
        }

        // The extension cancels an in-flight tool_permission_request when
        // the user presses Stop or the channel aborts. The webview hides
        // its prompt UI on `cancel_request`, but no `response` follows, so
        // without this handler the requestId leaks and the raised-hand
        // icon stays lit forever.
        if innerType == "cancel_request",
           let targetRequestId = inner["targetRequestId"] as? String,
           pendingPermissionRequestIds.remove(targetRequestId) != nil
        {
            pendingPermissionRequestInputs.removeValue(forKey: targetRequestId)
            pendingPermissionRequestToolNames.removeValue(forKey: targetRequestId)
            pendingPermissionRequestSuggestions.removeValue(forKey: targetRequestId)
            clearAskUserQuestionFlagIfMatching(targetRequestId)
            refreshAskingState()
        }
    }

    /// When an AskUserQuestion permission request resolves (response or
    /// cancel), also clear `lastAssistantHadAskUserQuestion` so the hand
    /// icon disappears immediately. Otherwise it would linger until the
    /// next assistant turn's `message_start` stream event.
    private func clearAskUserQuestionFlagIfMatching(_ requestId: String) {
        guard pendingAskUserQuestionRequestIds.remove(requestId) != nil,
              pendingAskUserQuestionRequestIds.isEmpty
        else { return }
        lastAssistantHadAskUserQuestion = false
    }

    /// Webview→host responses arrive via `userContentController`. When one
    /// matches a tracked permission request id, clear it.
    private func trackPermissionResponse(_ webviewMessage: [String: Any]) {
        guard webviewMessage["type"] as? String == "response",
              let requestId = webviewMessage["requestId"] as? String
        else { return }
        guard pendingPermissionRequestIds.remove(requestId) != nil else { return }
        pendingPermissionRequestInputs.removeValue(forKey: requestId)
        pendingPermissionRequestToolNames.removeValue(forKey: requestId)
        pendingPermissionRequestSuggestions.removeValue(forKey: requestId)
        clearAskUserQuestionFlagIfMatching(requestId)
        refreshAskingState()
    }

    /// Drop every transient activity signal (asking, waiting, subagent
    /// activity) and resync the bound session. Called when the shim/CLI
    /// exits so a crashed or disconnected session row doesn't keep a stale
    /// raised-hand, hourglass, or spinning subagent row — once the process
    /// is gone no protocol message will ever clear those sets organically.
    private func resetActivityState() {
        // The next CLI must report its gate again before a Slack question reaches it.
        slackGateReady = false
        outputRateStart = nil
        outputRateSawThinking = false
        turnTextBlocks = []
        turnPrompt = nil
        turnAssistantError = nil
        outstandingDialogRequests.removeAll()
        launchStateRequests.removeAll()
        pendingPermissionRequestIds.removeAll()
        pendingPermissionRequestInputs.removeAll()
        pendingPermissionRequestToolNames.removeAll()
        // Cleared with `…Inputs`, which it is keyed alongside: both are
        // per-outstanding-request state, and leaving one behind on a shim
        // exit accumulated entries for the life of the process.
        pendingPermissionRequestSuggestions.removeAll()
        pendingAskUserQuestionRequestIds.removeAll()
        lastAssistantHadAskUserQuestion = false
        pendingPermissionRequestOrder.removeAll()
        streamAskLine = nil
        // A request line names something no longer pending; a turn-end line stays for an unseen row.
        if attentionLineIsRequest { boundSession?.attentionLine = nil }
        attentionLineIsRequest = false
        pendingBackgroundTaskIds.removeAll()
        bgTaskIdMap.removeAll()
        checkoutAfterRemoval = nil
        pendingMove = nil
        // Benign today — the flag's only setter is always followed by an
        // apply that clears it first thing — but it is the one piece of this
        // subsystem's state the reset would otherwise skip, and "benign"
        // there is a conclusion someone has to re-derive by tracing. Clearing
        // it costs a line and removes the trace.
        bgIdleBackstopReadInFlight = false
        todoTracker = TodoTracker()
        subagentTracker = SubagentTracker()
        mirrorSubagentFilter = MirrorSubagentFilter()
        statusBarData?.subagents = []
        // A keep-alive in flight when the process died will never be answered,
        // and its latch is wide: it claims `command_lifecycle` and
        // `system/init` on the strength of the latch alone, with no echo
        // required. A latch that survived a reconnect would read the
        // reconnected session's first real turn as ours — its `result` arriving
        // with no echo logs a spurious `.error`, and had `echoSeen` survived
        // too, the whole turn would be invisible to the trackers. The 120 s
        // watchdog bounds that window but does not close it, and a reconnect
        // inside it is the normal case for SSH remote.
        endKeepAliveFlight()
        // A latch that survived a reconnect would hold every later reply in
        // the queue until it filled — the shim that set it is gone, so nothing will ever
        // flip `isWorking` to clear it the ordinary way. Also cancels the
        // watchdog, which would otherwise fire later against a shim that no
        // longer has anything for it to unlatch.
        endPhoneReplyFlight()
        awaitedStart = nil
        discardQueuedPhoneReplies()
        controlTurnReplyId = nil
        joiningReplies.removeAll()
        // The id of an event streamed by the shim that just died. The
        // reconnected session's first completion would otherwise carry it,
        // and the phone would drop that push against an event from before
        // the crash. `endPhoneReplyFlight` above already clears the reply
        // pair for the same reason.
        lastAssistantEventId = nil
        refreshAskingState()
        refreshWaitingState()
    }

    /// Recompute the asking flag from outstanding permission requests AND
    /// any pending AskUserQuestion tool call. Either condition flips the
    /// sidebar icon to "raised hand".
    ///
    /// AskUserQuestion is reflected as soon as we see the `tool_use` block,
    /// even while `isWorking` is still true — the CLI keeps streaming until
    /// the user picks an answer (no `result` fires meanwhile), so we'd
    /// otherwise stay stuck on the thinking flower forever.
    private func refreshAskingState() {
        let asking = !pendingPermissionRequestIds.isEmpty
            || lastAssistantHadAskUserQuestion
        boundSession?.isAsking = asking
        pendingPermissionRequestOrder.removeAll { !pendingPermissionRequestIds.contains($0) }
        let line: String?
        if let oldest = pendingPermissionRequestOrder.first {
            line = AttentionLine.forRequest(toolName: pendingPermissionRequestToolNames[oldest] ?? "",
                                            inputs: pendingPermissionRequestInputs[oldest])
        } else if lastAssistantHadAskUserQuestion {
            line = streamAskLine ?? "AskUserQuestion"
        } else if attentionLineIsRequest {
            line = nil  // The request it named is answered.
        } else {
            return  // The turn end owns the line.
        }
        attentionLineIsRequest = line != nil
        if boundSession?.attentionLine != line { boundSession?.attentionLine = line }
    }

    /// Recompute the waiting flag. We only flip the sidebar to "waiting" when
    /// Claude itself is idle — if `isWorking` is true the thinking flower
    /// takes precedence (and the user already knows the session is alive).
    ///
    /// Also owns the idle backstop's lifetime, which is not obvious from the
    /// name and matters at every call site: calling this starts or stops a
    /// repeating timer. See `syncBackgroundIdleBackstop`. (No count here —
    /// a comment that says how many callers there are goes stale on the next
    /// one added, and this one already had.)
    private func refreshWaitingState() {
        let wasWaiting = boundSession?.isWaiting == true
        let waiting = !isWorking && !pendingBackgroundTaskIds.isEmpty
        boundSession?.isWaiting = waiting
        if boundSession?.backgroundTaskCount != pendingBackgroundTaskIds.count {
            boundSession?.backgroundTaskCount = pendingBackgroundTaskIds.count
        }
        syncBackgroundIdleBackstop(waiting: waiting)
        // A background task can end with no `result` after it.
        if wasWaiting, !waiting, pendingMove != nil { moveWhenQuiet() }
    }

    /// Arm the idle backstop while a bg task is pending and Claude is idle,
    /// tear it down the moment either stops holding. Driven off the same
    /// `waiting` value `isWaiting` gets, so "the timer is running" and "this
    /// session has an unreconciled bg task" are one condition by construction
    /// — including the teardown paths (`resetActivityState` on shim
    /// exit/crash empties the map and lands here) which would otherwise each
    /// need to remember to cancel.
    private func syncBackgroundIdleBackstop(waiting: Bool) {
        guard waiting else {
            bgIdleBackstop?.cancel()
            bgIdleBackstop = nil
            return
        }
        guard bgIdleBackstop == nil else { return }
        scheduleBackgroundIdleBackstop()
    }

    /// One tick, which re-arms itself. Everything here runs on the main
    /// queue, so the whole mechanism is single-threaded: `refreshWaitingState`
    /// (main) arms it, `asyncAfter` delivers it back to main, and the tick
    /// re-checks its own precondition rather than trusting the arm — a
    /// `cancel()` that lands after the item is already dequeued does not
    /// stop the block, and by then the state may have moved on.
    private func scheduleBackgroundIdleBackstop() {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Clear FIRST: this item is spent either way, and leaving it
            // in place would make `syncBackgroundIdleBackstop` believe a
            // tick is still armed and skip re-arming forever.
            self.bgIdleBackstop = nil
            guard !self.isWorking, !self.pendingBackgroundTaskIds.isEmpty else { return }
            if !self.bgIdleBackstopReadInFlight {
                self.reconcileCompletedBackgroundTasks(trigger: .idleBackstop)
            }
            self.scheduleBackgroundIdleBackstop()
        }
        bgIdleBackstop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bgIdleBackstopInterval, execute: work)
    }

    /// Reconcile `pendingBackgroundTaskIds` against the session JSONL, either
    /// on the `isWorking: false→true` transition or from the idle backstop
    /// timer (see `bgIdleBackstop` for why the transition alone isn't
    /// enough). Only ids whose `<task-notification>` has already been written
    /// to the log get cleared; everything else stays pending so the hourglass
    /// keeps showing for bg tasks that are actually still running.
    ///
    /// Rationale: the CLI does NOT route `<task-notification>` user messages
    /// through the io_message stream (verified empirically), so we can't
    /// watch for completion directly. But the CLI does persist every
    /// task-notification to `~/.claude/projects/<encoded>/<sid>.jsonl` —
    /// both as a `queue-operation` enqueue and as the synthetic `user`
    /// message that wakes Claude. By the time we observe `isWorking` going
    /// true (first `stream_event` of the new turn), those JSONL entries are
    /// usually flushed — but NOT reliably, which is the whole of issue #132:
    /// a task's own `<task-notification>` can trigger the wake before its
    /// marker has landed, and that scan then reports the task still running.
    /// Treat a scan as authoritative about what it FOUND, never about what
    /// it didn't; `bgIdleBackstop` is what covers the difference.
    ///
    /// Scans from `min(pendingBackgroundTaskIds.values)` — the earliest launch
    /// offset captured at detection time. This bounds the read to bytes
    /// written since the bg launch and guarantees the completion marker (if
    /// any) is in the scanned window, regardless of how much intervening
    /// tool output Claude streamed. A fixed-size tail silently dropped the
    /// marker once the file grew past it (see the launch-offset comment on
    /// `pendingBackgroundTaskIds`).
    ///
    /// After the scan, every still-pending id's offset is advanced to the
    /// end of the scanned region. The marker for any of those ids is, by the
    /// scan's outcome, NOT in the bytes we just read; if it ever lands, it
    /// must lie at an offset ≥ the read's end, so the next scan only has to
    /// look at incremental file growth. Without this advance, a long-running
    /// bg task would force every subsequent scan to re-scan the whole growing
    /// region from the original launch offset — main-thread cost grows with
    /// the bg task's lifetime, not with what's actually new.
    ///
    /// Falls back to bulk-clear when the JSONL is unreachable (SSH remote
    /// runs the CLI on the other machine; a brand-new session may not have
    /// flushed yet; a folder-encoding mismatch). The "user-typed-while-bg"
    /// and "multi-bg first completion" edge cases reappear in that fallback
    /// path only — and only on a `.wake`, see `BackgroundReconcileTrigger`.
    private func reconcileCompletedBackgroundTasks(trigger: BackgroundReconcileTrigger) {
        let minOffset = pendingBackgroundTaskIds.values.min() ?? 0
        guard let path = sessionJSONLPath() else {
            guard trigger.allowsBulkClear else {
                // Nothing to scan and nothing this pass is allowed to assume.
                // Deliberately not disarming the timer: the path can start
                // resolving later in a session's life. What a tick that keeps
                // landing here costs depends on WHY the path is nil: on an
                // SSH remote, nothing at all — `sessionJSONLPath()` returns
                // at its `remoteHost` guard before touching the filesystem —
                // though the tick then never stops, because that guard can
                // never start passing. Locally it is the unresolved-path cost
                // described on `bgIdleBackstopInterval` — a full
                // `scanForTranscript` per tick, not a stat, because only hits
                // are remembered — and that case ends when the FILE appears,
                // not when the id does: a brand-new session's placeholder
                // resumeId is non-empty from spawn, so those are different
                // moments.
                logger.debug("[bg] idle backstop skipped (no JSONL access)")
                return
            }
            // Bulk-clear branch — pendingBackgroundTaskIds gets nuked because
            // we can't reconcile against a JSONL scan (no path). Sweep the
            // tracker too so running bg rows finish here rather than
            // persisting past the F1 exemption into a stuck spinner.
            let ids = Array(pendingBackgroundTaskIds.keys)
            let count = ids.count
            pendingBackgroundTaskIds.removeAll()
            bgTaskIdMap.removeAll()
            var subagentTransitioned = false
            let now = Date()
            for id in ids where subagentTracker.completeIfPresent(id: id, at: now) {
                subagentTransitioned = true
            }
            if subagentTransitioned {
                statusBarData?.subagents = subagentTracker.rows
            }
            logger.notice("[bg] \(trigger.logLabel, privacy: .public) bulk-cleared (no JSONL access) count=\(count, privacy: .public) subagentTransitioned=\(subagentTransitioned, privacy: .public)")
            refreshWaitingState()
            return
        }
        // Run the read on a background queue so a multi-MB JSONL doesn't
        // stall the main thread mid-scan. Ordering and QoS are argued on
        // `bgReadQueue` and not restated here; what matters at this call
        // site is that per-id offsets tolerate a stale read, because the
        // apply step only ever clears ids the read positively matched.
        if trigger == .idleBackstop { bgIdleBackstopReadInFlight = true }
        Self.bgReadQueue.async { [weak self] in
            let read = Self.readJSONLFromOffset(path: path, offset: minOffset)
            DispatchQueue.main.async { [weak self] in
                self?.applyBgReconcile(read: read, scannedFrom: minOffset, trigger: trigger)
            }
        }
    }

    /// Apply the result of an async scan back on the main actor. Split out
    /// from `reconcileCompletedBackgroundTasks(trigger:)` so the I/O can live
    /// off the main thread without leaking the state mutations off it.
    private func applyBgReconcile(read: (text: String, endOffset: JSONLByteOffset)?, scannedFrom minOffset: JSONLByteOffset, trigger: BackgroundReconcileTrigger) {
        if trigger == .idleBackstop { bgIdleBackstopReadInFlight = false }
        guard let read else {
            guard trigger.allowsBulkClear else {
                // A transient read failure says nothing about whether the bg
                // task finished, and unlike a wake there's no user action to
                // resolve against. Leave the map alone; the next tick reads
                // again from the same offset.
                logger.debug("[bg] idle backstop skipped (read failed)")
                return
            }
            // Read failed (I/O error during seek/readToEnd, file vanished
            // between our path probe and the open). Bulk-clear preserves
            // the documented contract of the offline path. Sweep the
            // tracker too so running bg rows finish here rather than
            // persisting past the F1 exemption into a stuck spinner.
            let ids = Array(pendingBackgroundTaskIds.keys)
            let count = ids.count
            pendingBackgroundTaskIds.removeAll()
            bgTaskIdMap.removeAll()
            var subagentTransitioned = false
            let now = Date()
            for id in ids where subagentTracker.completeIfPresent(id: id, at: now) {
                subagentTransitioned = true
            }
            if subagentTransitioned {
                statusBarData?.subagents = subagentTracker.rows
            }
            logger.notice("[bg] \(trigger.logLabel, privacy: .public) bulk-cleared (read failed) count=\(count, privacy: .public) subagentTransitioned=\(subagentTransitioned, privacy: .public)")
            refreshWaitingState()
            return
        }
        // Snapshot keys before mutating — iterating `.keys` while removing
        // from the dictionary is unsupported and can trap or silently
        // skip elements. The `Array(...)` copy is cheap (id strings only).
        var removed: [String] = []
        var subagentTransitioned = false
        for id in Array(pendingBackgroundTaskIds.keys)
        where Self.jsonlTailHasCompletion(tail: read.text, taskId: id)
        {
            pendingBackgroundTaskIds.removeValue(forKey: id)
            bgTaskIdMap.removeValue(forKey: id)
            if subagentTracker.completeIfPresent(id: id, at: Date()) {
                subagentTransitioned = true
            }
            removed.append(id)
        }
        if !removed.isEmpty {
            let scannedBytes = Self.scannedByteCount(end: read.endOffset, from: minOffset)
            logger.notice("[bg] \(trigger.logLabel, privacy: .public) jsonl-cleared ids=\(removed.joined(separator: ","), privacy: .public) bytes=\(scannedBytes, privacy: .public) remaining=\(self.pendingBackgroundTaskIds.count, privacy: .public) subagentTransitioned=\(subagentTransitioned, privacy: .public)")
            refreshWaitingState()
        }
        if subagentTransitioned {
            statusBarData?.subagents = subagentTracker.rows
        }
        // Advance every still-pending id to the read's end: their marker
        // wasn't in the bytes we just scanned (we just verified), so any
        // future marker must land at offset ≥ endOffset. Bounds the next
        // scan's read to file growth, not cumulative-since-launch.
        //
        // **Plain assignment, NOT `max(existing, read.endOffset)`.** The
        // offsets are therefore not monotonic, and that is deliberate: they
        // track a position in whatever file `readJSONLFromOffset` just read,
        // and that file can be replaced. When the recorded offset is past
        // EOF — a truncated or re-forked session log — the read restarts at
        // 0, so its `endOffset` legitimately lands *below* where the id was.
        // Assigning it re-homes the id into the new file. Keeping the larger
        // value instead strands it: the marker gets written near the start of
        // the new file, the file eventually grows past the stale offset, and
        // every later scan begins after the marker and never sees it — the
        // permanent stuck hourglass, which is worse in kind than the
        // re-scanning of a few hundred bytes that a backwards move costs.
        //
        // Recorded because `max` looks like the obvious tightening and was
        // tried: it went in during review, and review caught it.
        if !pendingBackgroundTaskIds.isEmpty {
            for id in Array(pendingBackgroundTaskIds.keys) {
                pendingBackgroundTaskIds[id] = read.endOffset
            }
        }
    }

    /// Serial background queue for the JSONL reconcile scan — both triggers,
    /// and shared process-wide by every `ShimProcess`. Serial guarantees
    /// overlapping scans apply in dispatch order, so the last write to a
    /// per-id offset is the one from the newest read rather than whichever
    /// read happened to finish last. (Ordered, not monotonic — see the
    /// advance in `applyBgReconcile` for why an offset may move backwards.)
    ///
    /// `userInitiated` was chosen for the wake path's "they just sent a
    /// message, the row's about to update" expectation, and the idle
    /// backstop's 15 s poll now rides the same queue at that QoS with no
    /// user action behind it. Left as one queue on purpose: the reads are
    /// small and serializing them is what the ordering guarantee rests on.
    private static let bgReadQueue = DispatchQueue(label: "sh.saqoo.Canopy.bgReadQueue", qos: .userInitiated)

    /// True when the JSONL tail contains a `<task-notification>` completion
    /// marker for `taskId`. The CLI emits the id verbatim inside both
    /// `queue-operation` enqueue lines and the synthetic `user` message,
    /// surrounded by literal `<tool-use-id>...</tool-use-id>` tags — see
    /// recent session JSONLs for fixtures. Extracted as a `static` so the
    /// probe can lock the contract without standing up a live shim — if the
    /// CLI ever changes the wrapper format, the probe goes red instead of
    /// the hourglass silently sticking on every session forever.
    static func jsonlTailHasCompletion(tail: String, taskId: String) -> Bool {
        tail.contains("<tool-use-id>\(taskId)</tool-use-id>")
    }

    /// Resolve the local path to the session's JSONL log, or nil if it is not
    /// reachable from this process (SSH remote sessions write on the other
    /// machine; a brand-new session may not yet have a session id).
    private func sessionJSONLPath() -> String? {
        guard remoteHost == nil else { return nil }
        guard let sid = activeSessionId ?? resumeSessionId, !sid.isEmpty else { return nil }
        // A hit is remembered so the 15 s reconcile tick keeps paying one
        // `fileExists` rather than `jsonlPath`'s scan fallback. The existence
        // check is what makes the cache self-invalidating: a relocation moves
        // the file out from under this path, the check fails, and the next
        // resolve finds it in its new folder. Keyed by session id because a
        // `/resume` can mint a new one mid-process, and the old id's path
        // would then be a live file for a different conversation.
        let decision = ResolvedJSONLCache.decide(
            cached: resolvedJSONL,
            sessionId: sid,
            exists: FileManager.default.fileExists(atPath:)
        )
        if case .reuse(let path) = decision { return path }
        let found = Self.jsonlPath(sessionId: sid, workingDirectory: workingDirectory)
        resolvedJSONL = found.map { (sid, $0) }
        return found
    }

    /// The cache decision behind `sessionJSONLPath()`, split out so the probe
    /// can pin it — it needs a live shim otherwise, and it is the one piece of
    /// this feature whose failure is the feature's own motivating bug coming
    /// back. Dropping the existence check leaves the reconcile scanning a path
    /// the relocation moved away, FOR THE LIFE OF THE PROCESS: a resolvable
    /// but dead path never reaches the wake-path bulk clear that exists for
    /// the unresolvable case, so the hourglass sticks permanently. Dropping
    /// the id check hands the reconcile a live file belonging to a different
    /// conversation after a `/resume` mints a new id.
    ///
    /// A pure decision with the filesystem injected, because both failures
    /// above are silent and neither is reachable from an assertion while the
    /// logic lives inline.
    enum ResolvedJSONLCache {
        enum Decision: Equatable {
            /// The remembered path is still good; skip the lookup.
            case reuse(String)
            /// Nothing usable remembered — resolve, then remember the hit.
            case resolve
        }

        static func decide(
            cached: (sessionId: String, path: String)?,
            sessionId: String,
            exists: (String) -> Bool
        ) -> Decision {
            guard let cached, cached.sessionId == sessionId else { return .resolve }
            return exists(cached.path) ? .reuse(cached.path) : .resolve
        }
    }

    /// Last successfully resolved JSONL path and the session id it belongs to.
    /// Only ever holds a path that existed when it was written — see
    /// `sessionJSONLPath()` for why that is the whole invalidation strategy.
    ///
    /// The whole FEATURE rests on relocation being a MOVE, and this cache is
    /// only where that shows up most sharply: the old path stops existing, so
    /// the check fails and the next resolve finds the file in its new folder.
    /// A CLI that copied instead, or left a stub behind, would defeat the
    /// primary lookup too — the stub under the spawn folder wins the encoded
    /// stat and `relocatedWorkingDirectory` then answers "no move" from the
    /// folder guard, cache or no cache. Here it would keep this entry alive
    /// forever with nothing in THIS cache able to notice — the reconcile would
    /// scan a file that never grows and the branch label would stay on the
    /// spawn directory. Measured as a move on 2.1.258; recorded as the
    /// dependency it is rather than guarded against, since nothing here can
    /// distinguish a stub from the real file.
    private var resolvedJSONL: (sessionId: String, path: String)?

    /// Static form of `sessionJSONLPath()` for callers that don't have an
    /// instance handy yet (init-time historic-id snapshot). Returns the first
    /// existing `~/.claude/projects/<encoded>/<sid>.jsonl` path across the
    /// encoded-folder candidates, else the one the directory scan finds, else
    /// nil when the session log isn't on disk at all (a brand-new session
    /// whose CLI hasn't flushed its first record yet).
    ///
    /// **The encoded folder is derived from `workingDirectory`, which is frozen
    /// at spawn — and a session can MOVE**, taking its transcript with it. What
    /// that costs *here* is the background-task reconcile losing the file it
    /// scans for completion markers, and `init`'s `historicToolUseIds`
    /// losing the file it snapshots — both silently. (Title generation
    /// breaks the same way but resolves independently; it takes the fallback
    /// at its own call site.) The measurement, and
    /// why the session id is the only usable key, are on
    /// `ClaudeSessionHistory.scanForTranscript`.
    static func jsonlPath(sessionId: String, workingDirectory: URL) -> String? {
        guard !sessionId.isEmpty else { return nil }
        let home = NSHomeDirectory()
        let fm = FileManager.default
        for encoded in ClaudeSessionHistory.encodedFolderCandidates(for: workingDirectory.path) {
            let path = "\(home)/.claude/projects/\(encoded)/\(sessionId).jsonl"
            if fm.fileExists(atPath: path) {
                return path
            }
        }
        // The scan is shared with `sessionFileExists`, which needs the same
        // fallback for the same reason: see `ClaudeSessionHistory` for the
        // measurement and for why the id is the only usable key. It stays a
        // fallback partly because `jsonlPath` runs on the main actor here —
        // callers that poll hold the resolved path rather than re-asking, see
        // `sessionJSONLPath()`.
        return ClaudeSessionHistory.scanForTranscript(sessionId: sessionId)
    }

    /// The directory a session has moved to by `relocated` records, else the frozen one.
    static func effectiveVCSDirectory(
        jsonlPath: String?,
        workingDirectory: URL,
        relocated: (String, URL) -> URL? = {
            ShimProcess.relocatedWorkingDirectory(jsonlPath: $0, workingDirectory: $1)
        }
    ) -> URL {
        guard let jsonlPath else { return workingDirectory }
        return relocated(jsonlPath, workingDirectory) ?? workingDirectory
    }

    /// The directory the branch label and the move refusal read: the last record's `cwd`, else `effectiveVCSDirectory`.
    /// On CLI 2.1.325 `EnterWorktree` changes only the records' `cwd` (no `relocated`, the transcript
    /// stays in its folder), and a Bash `cd` moves it into a subdirectory, which `git` reads the same.
    /// The CLI re-appends the session's last `relocated` at every turn end, after those records, so a
    /// `relocated` after the `cwd` wins only when the `cwd` is outside it and not in a worktree:
    /// a fresh move-session, whose new `cwd` arrives with the next turn.
    ///
    /// The `init` site calls the session-id form, the per-turn site the path form with its cached path.
    /// The remote gate is not an optimisation: an SSH session's transcript is on the other machine, and a
    /// local transcript with the same id would hand `detectVCSInfo` a LOCAL directory for a REMOTE session.
    static func branchDirectory(
        sessionId: String?,
        isLocal: Bool,
        workingDirectory: URL,
        lookup: (String, URL) -> String? = { ShimProcess.jsonlPath(sessionId: $0, workingDirectory: $1) },
        recordCwd: (String) -> ClaudeSessionHistory.RecordCwd? = { ClaudeSessionHistory.lastRecordCwd(atPath: $0) },
        relocated: (String, URL) -> URL? = {
            ShimProcess.relocatedWorkingDirectory(jsonlPath: $0, workingDirectory: $1)
        }
    ) -> URL {
        guard isLocal, let sessionId, !sessionId.isEmpty else { return workingDirectory }
        return branchDirectory(jsonlPath: lookup(sessionId, workingDirectory), workingDirectory: workingDirectory,
                               recordCwd: recordCwd, relocated: relocated)
    }

    /// The nearest ancestor-or-self holding `.jj` or `.git`, else `dir`: `detectVCSInfo` looks for `.jj`
    /// only in the directory it is given, so a jj-colocated repo read from a subdirectory falls to git's
    /// detached HEAD and the label goes blank.
    static func vcsRoot(of dir: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        var candidate = dir
        while candidate.path != "/" {
            if exists(candidate.appendingPathComponent(".jj").path) || exists(candidate.appendingPathComponent(".git").path) {
                return candidate
            }
            candidate = candidate.deletingLastPathComponent()
        }
        return dir
    }

    static func branchDirectory(
        jsonlPath: String?,
        workingDirectory: URL,
        recordCwd: (String) -> ClaudeSessionHistory.RecordCwd? = { ClaudeSessionHistory.lastRecordCwd(atPath: $0) },
        relocated: (String, URL) -> URL? = {
            ShimProcess.relocatedWorkingDirectory(jsonlPath: $0, workingDirectory: $1)
        }
    ) -> URL {
        guard let jsonlPath, let record = recordCwd(jsonlPath) else {
            return effectiveVCSDirectory(jsonlPath: jsonlPath, workingDirectory: workingDirectory, relocated: relocated)
        }
        let cwd = vcsRoot(of: URL(fileURLWithPath: record.cwd).standardizedFileURL)
        guard let moved = record.relocatedAfter else { return cwd }
        let movedPath = URL(fileURLWithPath: moved).standardizedFileURL.path
        // Resolved, since `~/Documents/repos` → `~/repos` spellings both occur here.
        let realCwd = cwd.resolvingSymlinksInPath().path
        let realMoved = URL(fileURLWithPath: movedPath).resolvingSymlinksInPath().path
        let insideMove = realCwd == realMoved || realCwd.hasPrefix(realMoved + "/")
        var inWorktree = false
        var dir = cwd
        while dir.path != "/" && !inWorktree {
            inWorktree = GitWorktree.isManagedWorktree(dir)
            dir = dir.deletingLastPathComponent()
        }
        return insideMove || inWorktree ? cwd : URL(fileURLWithPath: movedPath)
    }

    /// The directory a session has MOVED to since spawn, or nil when it is
    /// still where `workingDirectory` says. See
    /// `ClaudeSessionHistory.scanForTranscript` for what moves a session and
    /// why nothing on the wire reports it.
    ///
    /// The cheap half is the guard: a relocated transcript lives under a
    /// folder that is not one of `workingDirectory`'s encodings, so a string
    /// comparison answers "did it move?" without reading the file. Only after
    /// that does this pay for `ClaudeSessionHistory.cwd(atPath:)`, which
    /// returns the latest `relocated` record's `relocatedCwd`, else the header
    /// `cwd` — which is why the equality guard below is not redundant.
    ///
    /// So a session that never moves costs one folder-name comparison per
    /// turn. **A session that HAS moved pays `extractMetadata`'s head read
    /// plus a 32 KB tail on every turn for the rest of its life** — up to
    /// `metadataHeadSize` and, on escalation, `metadataMaxScanSize`; less than
    /// that only on a transcript smaller than the window, which the measured
    /// population is emphatically not (10–46 MB, see below) — off the main
    /// actor. That is the common case for this feature, not an edge,
    /// and it is uncached: the answer is re-derived per turn because a session
    /// can move again.
    ///
    /// **A `relocated` record outside the bounded window is still found.**
    /// `cwd(atPath:)` reads a head chunk plus a 32 KB tail and the header `cwd`
    /// is never rewritten, so on the four real relocated transcripts here
    /// (10–46 MB) the bounded read alone misses the last record for roughly one
    /// position in ten. When its answer is not the folder the transcript is
    /// filed under, `ClaudeSessionHistory.relocationPastTail` reads the last
    /// record from the whole transcript, from a kept offset.
    /// `ClaudeSessionHistory.resolveProjectPath` then reconciles the cwd
    /// against the folder. Passing a non-nil `extractedCwd` is load-bearing, but only
    /// for one half of it: it makes that helper's final `return decoded`
    /// unreachable, so a decoded folder name is never synthesised out of thin
    /// air. The extracted cwd itself comes back UNCHECKED from two of the
    /// three reachable branches — so a worktree deleted out from under a live
    /// session still reaches `detectVCSInfo`, which answers nil for it and
    /// blanks the pill rather than falling back to the spawn branch. Known,
    /// unguarded, and the reason is that the guard is one more thing that can
    /// be wrong; it is recorded here instead of asserted away.
    ///
    /// Symlinks are resolved on both sides because they are not hypothetical
    /// here: `~/Documents/repos` is a symlink to `~/repos` on this machine and
    /// BOTH spellings exist as project folders, with three real transcripts
    /// carrying a `relocatedCwd` spelled the other way from their own folder.
    /// Compared unresolved, those report a move on every turn — buying a full
    /// header read and a `git`/`jj` subprocess each time for a directory that
    /// never changed.
    static func relocatedWorkingDirectory(jsonlPath: String, workingDirectory: URL) -> URL? {
        let folder = URL(fileURLWithPath: jsonlPath).deletingLastPathComponent().lastPathComponent
        // BOTH spellings, because the cheap exit has to cover the same ground
        // the expensive comparison at the bottom does. Measured here: three of
        // the four real relocated transcripts on this machine are stored under
        // the `~/repos` encoding while their own cwd says `~/Documents/repos`,
        // which is a symlink to it. Comparing only the raw spelling never
        // short-circuits for a session opened by the other name, so it pays a
        // full `extractMetadata` read plus `decodePath`'s filesystem walk every
        // turn — forever, on a session that never moved — and only the final
        // resolved comparison catches it. The answer was right; the documented
        // "one folder-name comparison per turn" was not.
        guard !ClaudeSessionHistory.isTranscriptFolder(folder, of: workingDirectory.path) else { return nil }
        guard let cwd = ClaudeSessionHistory.cwd(atPath: jsonlPath), !cwd.isEmpty else { return nil }
        let resolved = ClaudeSessionHistory.resolveProjectPath(
            extractedCwd: cwd, projectEncoded: folder
        )
        let moved = URL(fileURLWithPath: resolved).standardizedFileURL.resolvingSymlinksInPath()
        let frozen = workingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        // Compare the PATH STRINGS, not the URLs. `standardizedFileURL` marks
        // an existing directory with a trailing slash while
        // `resolvingSymlinksInPath()` on a path that went through a symlink
        // does not, so the two sides disagree on the marker whenever exactly
        // one of them was spelled through a link — and `URL` equality is over
        // the whole absoluteString, not the path. Non-symlinked spellings do
        // compare equal either way, which is precisely why nothing caught this
        // in the first round: every fixture then was built from paths that do
        // not exist. The probe's symlink assertion is built from real
        // directories and went red immediately.
        guard moved.path != frozen.path else { return nil }
        return moved
    }

    /// Read the given JSONL from byte 0 up to `upToOffset` (or EOF, whichever
    /// comes first) and collect every `toolu_…` id that appears. Used at
    /// spawn to snapshot the set of ids the CLI knows about from prior
    /// turns — see `historicToolUseIds`. Callers pass `historicJsonlBound`
    /// to keep the read strictly on pre-spawn bytes; anything appended by
    /// the current shim's own turns is skipped so a live bg tool_use id
    /// can't leak into the historic set.
    ///
    /// The pattern is deliberately loose (any `toolu_[A-Za-z0-9]{16,40}`
    /// substring): CC uses that id shape for both `assistant` `tool_use.id`
    /// and `user` `tool_result.tool_use_id` blocks, plus the
    /// `<tool-use-id>` completion wrapper — matching any occurrence catches
    /// them all without JSON parsing the session log (which can be tens of
    /// MB for long sessions). The price is over-inclusion of ids that only
    /// ever appeared in a `tool_result` and never as a launch, but that's
    /// harmless: those ids were never valid bg-launch candidates anyway,
    /// and Anthropic's id space is wide enough that a new `toolu_…`
    /// colliding with a historic one is astronomically unlikely.
    ///
    /// See `extractToolUseIds(fromText:)` for the scan implementation and the
    /// macOS 26 Tahoe libdispatch rationale for avoiding `NSRegularExpression`.
    /// `toolu_…` is pure ASCII, so both the lossy `String(decoding:)`
    /// conversion here and the subsequent UTF-8 byte scan in the text variant
    /// are robust to any invalid bytes in surrounding Japanese/emoji content.
    private static func extractToolUseIds(fromPath path: String, upToOffset bound: JSONLByteOffset) -> Set<String> {
        guard bound > 0 else { return [] }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            // File vanished between the `fileExists` probe in
            // `sessionJSONLPath`/`jsonlPath` and here. Expected/recoverable —
            // debug level so the log stays quiet in normal operation.
            logger.debug("[bg] extractToolUseIds: file vanished path=\(path, privacy: .private)")
            return []
        }
        defer { try? handle.close() }
        let data: Data
        do {
            // `FileHandle(forReadingAtPath:)` opens at offset 0; no seek needed
            // and adding one would only obscure which call raised on failure.
            // `read(upToCount:)` returns fewer bytes if EOF hits first — no
            // clamp needed vs. the actual file size.
            data = try handle.read(upToCount: Int(clamping: bound)) ?? Data()
        } catch {
            // Genuine I/O failure (EPERM/EACCES/EIO) — surface at warning
            // level so a sandbox regression that silently disables historic
            // filtering shows up in the unified log. Matches `jsonlFileSize`
            // and `readJSONLFromOffset` in this same file.
            logger.warning("[bg] extractToolUseIds I/O error: \(error.localizedDescription, privacy: .public) path=\(path, privacy: .private)")
            return []
        }
        let text = String(decoding: data, as: UTF8.self)
        return extractToolUseIds(fromText: text)
    }

    /// Text-only variant of `extractToolUseIds(fromPath:upToOffset:)` so the
    /// probe can lock the scanner without touching the filesystem.
    ///
    /// Pure-Swift UTF-8 scan — deliberately does NOT use `NSRegularExpression`.
    /// Under macOS 26 Tahoe, `NSRegularExpression.enumerateMatches` invoked on
    /// a background dispatch queue trips a spurious main-thread precondition
    /// inside Foundation and crashes the process with
    /// `BUG IN CLIENT OF LIBDISPATCH: Block was expected to execute on queue
    /// [com.apple.main-thread]` — even when the closure never touches main.
    /// The historic-id loader has to run off-main (session JSONLs can be
    /// tens of MB), so we scan bytes directly:
    ///   - Match the literal `toolu_` prefix
    ///   - Collect 16..40 following `[A-Za-z0-9]` bytes
    ///   - Reject if the next byte is `[A-Za-z0-9_]` (mirrors the regex's
    ///     `(?![A-Za-z0-9_])` — an overlong id must be captured whole or
    ///     dropped entirely, never truncated to a 40-char prefix)
    /// All target bytes are ASCII, so the UTF-8 view is safe against any
    /// multi-byte characters in surrounding Japanese / emoji content.
    static func extractToolUseIds(fromText text: String) -> Set<String> {
        var out = Set<String>()
        let bytes = Array(text.utf8)
        let n = bytes.count
        // "toolu_"
        let prefix: [UInt8] = [0x74, 0x6f, 0x6f, 0x6c, 0x75, 0x5f]
        let prefixLen = prefix.count
        guard n >= prefixLen + 16 else { return out }
        var i = 0
        while i <= n - prefixLen {
            // Fast reject on first byte mismatch.
            if bytes[i] != prefix[0] {
                i += 1
                continue
            }
            var matched = true
            for k in 1..<prefixLen where bytes[i + k] != prefix[k] {
                matched = false
                break
            }
            if !matched {
                i += 1
                continue
            }
            let idStart = i
            let bodyStart = i + prefixLen
            var end = bodyStart
            while end < n && Self.isAsciiAlnum(bytes[end]) {
                end += 1
            }
            let bodyLen = end - bodyStart
            if bodyLen >= 16, bodyLen <= 40,
               end == n || !Self.isAsciiAlnumOrUnderscore(bytes[end])
            {
                // Slice is guaranteed ASCII (prefix + [A-Za-z0-9]*), so
                // String(decoding:as:) never inserts replacement characters.
                out.insert(String(decoding: bytes[idStart..<end], as: UTF8.self))
            }
            // Advance past the scanned run so a valid match's trailing byte
            // can't seed a phantom re-match. When bodyLen == 0 (bare
            // "toolu_" with no alnum) we still advance by prefixLen.
            i = max(end, i + prefixLen)
        }
        return out
    }

    @inline(__always)
    private static func isAsciiAlnum(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) // 0-9
            || (c >= 0x41 && c <= 0x5A) // A-Z
            || (c >= 0x61 && c <= 0x7A) // a-z
    }

    @inline(__always)
    private static func isAsciiAlnumOrUnderscore(_ c: UInt8) -> Bool {
        isAsciiAlnum(c) || c == 0x5F // _
    }

    /// Pull the `[A-Za-z0-9]+` run that immediately follows `prefix` in
    /// `text`. Returns nil when the prefix is absent or the run is empty.
    /// Shared by `extractLaunchAckTaskId` / `extractStoppedTaskId` so a
    /// CLI wording change only needs one scanner to update. Kept as a
    /// byte-scan for consistency with `extractToolUseIds(fromText:)`; the
    /// isolation hazard that makes closure-free code load-bearing off the
    /// main thread is explained once, on `wholeLinePrefixLength`, and not
    /// restated here — three copies of one mechanism is how the framings
    /// drift apart.
    private static func extractAlnumAfterPrefix(_ text: String, prefix: String) -> String? {
        guard let prefixRange = text.range(of: prefix) else { return nil }
        let rest = text[prefixRange.upperBound...]
        var end = rest.startIndex
        while end < rest.endIndex {
            guard let ascii = rest[end].asciiValue, isAsciiAlnum(ascii) else { break }
            end = rest.index(after: end)
        }
        let id = String(rest[rest.startIndex..<end])
        return id.isEmpty ? nil : id
    }

    /// Captures the opaque CLI-side id a later `TaskStop` will name in
    /// `input.task_id`, so `bgTaskIdMap` can reverse-lookup back to the
    /// Swift-side `toolu_…` we track in `pendingBackgroundTaskIds`. Returns
    /// nil on no match, empty match, or a non-alphanumeric-only run.
    /// Probe-callable (`static`) so a CLI wording change goes red here
    /// instead of leaving the hourglass stuck.
    ///
    /// **Two ack wordings, because the CLI has two background mechanisms.**
    /// A `run_in_background` Bash acks with
    /// `"Command running in background with ID: <task_id>. Output is being
    /// written to: …"` (`b5nt1jeth`-shaped id). An async `Agent` acks with
    /// `"Async agent launched successfully.…\nagentId: <id> (internal ID …)"`
    /// (`a43f5f7881f8bf5de`-shaped) and never uses the Bash phrase — so the
    /// single-prefix version of this function returned nil for every
    /// background Agent it was asked about, and the TaskStop purge path was
    /// dead for those (issue #132). Both agent wordings currently on disk —
    /// with and without the "(This tool result is internal metadata …)"
    /// clause — carry the same `agentId: ` lead-in, so one prefix covers
    /// both. It is the only shared token sitting immediately before the id;
    /// they have other text in common, just not adjacent to what we want.
    ///
    /// The clause first appears in **CLI 2.1.199**, not 2.1.226 as issue
    /// #132 says — measured twice, independently, across the top-level
    /// session JSONLs in `~/.claude/projects` (~2,330 files; the ~6,000
    /// more under `<session-id>/subagents/` were checked separately and
    /// fall inside the legacy range). The last clause-free ack is 2.1.197
    /// and there is no 2.1.198 in the corpus, so the introduction sits
    /// somewhere in that gap — the single 2.1.199 sighting is the earliest
    /// evidence, not a proven boundary. 2.1.226 was just the version in use
    /// when the issue was filed, and the correction matters at a scale no
    /// off-by-one would: the Agent ack has been unparsed for roughly 27
    /// releases, not since last week.
    ///
    /// A third shape exists in older logs — `"Spawned successfully.\n
    /// agent_id: <name>@<team>…"`, from the retired teams / mailbox
    /// mechanism: 72 acks over 54 distinct launches in 14 files. Note
    /// `agent_id` with an underscore and a non-alphanumeric id, so it
    /// returns nil here — and 44 of those 72 came from a `tool_use` that
    /// `isBackgroundLaunchBlock` WOULD have accepted, so they were pending
    /// and did trip the drift warning at the call site. Deliberately
    /// unhandled; recorded so the survey above is not read as "these are
    /// the only two shapes that ever existed".
    ///
    /// "It was asked about" used to exclude a large and growing set: the
    /// Agent tool runs subagents in the background by default, so a caller
    /// that omits `run_in_background` produces a launch block with no such
    /// key, and `isBackgroundLaunchBlock` requires one. Measured across
    /// local session JSONLs: 52 of 2,312 async-agent launches overall, and
    /// 31 of 167 in the most recent month. Those are now picked up from
    /// their ack instead — see `isAsyncAgentLaunchAck` — so this function
    /// IS called for them, one `tool_result` later than for a flagged
    /// launch. What is still not covered: a launch whose ack never arrives,
    /// and a launch made by a subagent. That last one is worth stating
    /// precisely, because the obvious summary is wrong in both directions:
    /// 66 subagent-made async launches do exist in the corpus (all 2026-03,
    /// 63 of them flag-carrying), and `detectBackgroundTaskLaunch` has no
    /// `parent_tool_use_id` gate, so the flagged ones ARE registered today —
    /// they just never get ack-mapped, because `processUserToolResults`
    /// returns on that field. The 3 no-key ones are invisible. Not widened
    /// here: the population is small, entirely historical, and the ack for
    /// such a launch is addressed to a conversation this map does not model.
    ///
    /// That the agent id is the SAME id space TaskStop uses is measured, not
    /// assumed: live JSONLs hold `"name":"TaskStop","input":{"task_id":
    /// "a9109847eff04238e"}` alongside `Successfully stopped task:
    /// a9109847eff04238e`, i.e. `a`-shaped ids flow through the stop path
    /// exactly like `b`-shaped ones.
    ///
    /// A prefix this generic is safe because of where it's read: the caller
    /// only reaches it for a `tool_use_id` that is a pending bg launch. Note
    /// that is no longer purely a fact about the launch — an ack-registered
    /// id became pending moments earlier, from this same text — so the
    /// non-circular half of the guarantee now lives in
    /// `isAsyncAgentLaunchAck` (which demands the ack's shape) and in the
    /// caller's Agent-row corroboration, not in this sentence alone.
    static func extractLaunchAckTaskId(_ text: String) -> String? {
        extractAlnumAfterPrefix(text, prefix: "Command running in background with ID: ")
            ?? extractAlnumAfterPrefix(text, prefix: "agentId: ")
    }

    /// CLI TaskStop result pattern (verbatim): content is a JSON-object
    /// *string* whose `message` field starts with
    /// `"Successfully stopped task: <task_id> …"`. Captures `<task_id>` so
    /// `processUserToolResults` can purge even if the corresponding
    /// `TaskStop` tool_use was missed (shim replay race). Same nil-on-
    /// empty / non-alnum rules as `extractLaunchAckTaskId`.
    static func extractStoppedTaskId(_ text: String) -> String? {
        extractAlnumAfterPrefix(text, prefix: "Successfully stopped task: ")
    }

    /// Flatten a `tool_result` block's `content` into plain text. The CLI
    /// emits two shapes: (1) a plain `String` (bg-launch ack, TaskStop
    /// result JSON string); (2) an array of `{type:"text", text:"…"}`
    /// sub-blocks (joined with `\n`). Anything else returns `""` so
    /// callers can treat "no usable text" and "empty content" the same.
    nonisolated static func extractToolResultText(_ block: [String: Any]) -> String {
        if let s = block["content"] as? String {
            return s
        }
        guard let parts = block["content"] as? [[String: Any]] else { return "" }
        var texts: [String] = []
        for part in parts {
            guard part["type"] as? String == "text",
                  let t = part["text"] as? String
            else { continue }
            texts.append(t)
        }
        return texts.joined(separator: "\n")
    }

    /// Read a JSONL file from `offset` to EOF. Returns the lossy-decoded
    /// text of EVERYTHING read, alongside an end offset covering only the
    /// WHOLE LINES within it (`start` + `wholeLinePrefixLength`) — the two
    /// deliberately disagree whenever the read lands mid-append, and the
    /// body says why. The end offset is a *byte* count, so it can be stored
    /// back into `pendingBackgroundTaskIds` for the scan advance without
    /// going through `String.utf8.count` — which inserts replacement
    /// characters for invalid sequences and therefore diverges from the
    /// actual file byte position.
    ///
    /// Returns nil only on real I/O failure (handle open, seek, read). A
    /// `.wake` caller then falls back to bulk-clear; an idle pass leaves the
    /// map untouched — see `BackgroundReconcileTrigger`. Lossy UTF-8 decoding
    /// is intentional: an offset that lands mid-line possibly straddles a
    /// multibyte boundary, and a strict decoder would nil out on every
    /// reconcile pass for Japanese-heavy sessions, degrading the wake path to
    /// bulk-clear and the idle path to doing nothing at all. (This used to
    /// cite `ClaudeSessionHistory.extractMetadata` as the same pattern; that
    /// function reads whole lines now and drops partial ones rather than
    /// repairing them. Only its tail scan still decodes lossily, and for the
    /// narrower reason that it discards its own first line anyway.) The
    /// substring match further
    /// down looks for ASCII-only `<tool-use-id>…</tool-use-id>` markers,
    /// which live on later, fully-formed lines.
    private static func readJSONLFromOffset(path: String, offset: JSONLByteOffset) -> (text: String, endOffset: JSONLByteOffset)? {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            // Race window: file existed at the `fileExists` probe in
            // `sessionJSONLPath` but is gone now. Expected/recoverable.
            logger.debug("[bg] readJSONLFromOffset open failed path=\(path, privacy: .private)")
            return nil
        }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            // Only clamp when offset is strictly past EOF (file was truncated
            // or rotated). The `==` case is the steady state — nothing new
            // appended since the last advance — and reading 0 bytes from
            // there is the correct (and cheap) answer. The earlier `<`
            // boundary re-scanned the whole file on every scan when nothing
            // new had been written.
            let start = offset <= size ? offset : 0
            try handle.seek(toOffset: start)
            let data = try handle.readToEnd() ?? Data()
            // **Match on everything read; advance only past whole lines.**
            // The two are separate requirements and conflating them costs a
            // marker either way round:
            //
            // - The ADVANCE needs a whole-line boundary. The caller moves
            //   every still-pending id up to `endOffset` on the promise that
            //   the marker cannot be in already-scanned bytes, and a scan
            //   landing mid-append would otherwise consume the front half of
            //   a `<tool-use-id>…</tool-use-id>` tag, advance past it, and
            //   leave no later scan able to see the tag whole. Rare when
            //   scans only happened at turn boundaries; routine now that the
            //   idle backstop reads while the CLI is writing (issue #132).
            // - The MATCH needs no such thing, because the marker is
            //   self-delimiting: seeing the closing tag proves it whole. So
            //   `text` is every byte read. Truncating it to the last newline
            //   too — which this function did on its first revision — throws
            //   away markers that are fully present in an unterminated tail,
            //   and if the CLI died mid-write and the session forked into a
            //   new JSONL, that file never grows again and the hourglass
            //   sticks for good. Matching on the unterminated tail is safe: a
            //   positive match removes the id, so its offset is never read.
            //
            // No newline at all → nothing is advanced (`endOffset == start`)
            // and the next pass re-reads the same bytes, which is the honest
            // answer for a scan that saw no complete line.
            let endOffset = start + JSONLByteOffset(Self.wholeLinePrefixLength(data))
            return (text: String(decoding: data, as: UTF8.self), endOffset: endOffset)
        } catch {
            // Genuine I/O failure (EPERM/EACCES/EIO/EBADF). Shouldn't happen
            // in normal operation; surface it so a sandbox/disk regression
            // isn't masked as the documented "JSONL unreachable" fallback.
            // `offset=` in the message pinpoints whether `seek` or `seekToEnd`
            // tripped — `localizedDescription` alone elides the call site.
            logger.warning("[bg] readJSONLFromOffset I/O error at offset=\(offset, privacy: .public): \(error.localizedDescription, privacy: .public) path=\(path, privacy: .private)")
            return nil
        }
    }

    /// How many bytes a scan covered, for the `[bg]` log line only.
    ///
    /// Guarded subtraction, because the operands can invert:
    /// `readJSONLFromOffset` clamps its start to 0 when the recorded offset
    /// is past EOF (a truncated or re-forked session file), so `end` can
    /// legitimately land BELOW the offset we asked for. In that case the
    /// scan started at 0 and `end` IS the count. `JSONLByteOffset` is
    /// `UInt64`, so the unguarded subtraction does not merely print a silly
    /// number — it traps, which would mean **a crash raised by a log line**.
    /// That is the unusual risk profile worth the extra function: `internal`
    /// so the probe pins it, since inlining the subtraction back is an easy
    /// and invisible way to reintroduce the abort.
    static func scannedByteCount(end: JSONLByteOffset, from start: JSONLByteOffset) -> JSONLByteOffset {
        end >= start ? end - start : end
    }

    /// Bytes of `data` that form whole lines: everything up to and including
    /// the last newline, or 0 when there is none. This is how far a scan is
    /// allowed to advance its per-id offsets — see `readJSONLFromOffset`, and
    /// invariant 1 on `pendingBackgroundTaskIds` for what the whole-line rule
    /// protects.
    ///
    /// Split out and `internal` for the reason `jsonlTailHasCompletion` and
    /// `extractLaunchAckTaskId` are: the probe can then pin the rule, and the
    /// failure it guards against — an offset advanced past a marker nothing
    /// will ever re-read — is silent, permanent, and indistinguishable from
    /// the bug this whole subsystem exists to prevent. The byte arithmetic is
    /// also the one part of the read that a later "simplify" would plausibly
    /// touch without a file to test against.
    ///
    /// **No closure literal here, and that is not style.** `ShimProcess`
    /// conforms to `WKScriptMessageHandler`, which the SDK marks
    /// `WK_SWIFT_UI_ACTOR`, so global-actor inference makes the WHOLE CLASS
    /// `@MainActor` — this `static` included. A closure literal written here
    /// inherits that isolation, and handing it to a stdlib callback taking a
    /// plain (non-`Sendable`) function makes the compiler emit a main-queue
    /// check at the closure's entry; this runs on `bgReadQueue`, so an
    /// innocuous `.map { … }` aborts the process on the first read with
    /// `BUG IN CLIENT OF LIBDISPATCH: Block was expected to execute on queue
    /// [com.apple.main-thread]`. Measured, not theorised — that crash is what
    /// sent this function's first version back, and the check is visible in
    /// the binary as a `swift_task_isCurrentExecutor` call inside the
    /// closure's own symbol.
    ///
    /// State the rule narrowly, because the broad version is wrong twice
    /// over: it is about NON-`@Sendable` closure LITERALS WRITTEN IN THIS
    /// CLASS, on a path reachable from a background queue. A `@Sendable`
    /// parameter cannot inherit isolation, which is why the
    /// `bgReadQueue.async { … }` closure a few hundred lines up is fine; and
    /// a stdlib higher-order call is fine too (`lastIndex(of:)` below reaches
    /// `lastIndex(where:)`, whose closure is written inside the stdlib and
    /// inherits nothing from here). There is also a one-keyword escape:
    /// marking a member `nonisolated` drops both the inference and the
    /// emitted check. Not used here — the surrounding invariants are
    /// documented against this shape — but it is the fix, not closure
    /// avoidance. See the NSRegularExpression note in CLAUDE.md: same
    /// mechanism from the outside, `enumerateMatches` takes a closure written
    /// at the call site and `numberOfMatches` does not.
    static func wholeLinePrefixLength(_ data: Data) -> Int {
        guard let newline = data.lastIndex(of: UInt8(ascii: "\n")) else { return 0 }
        // `distance(from: data.startIndex, …)` rather than the index itself:
        // `readToEnd()` hands back a zero-based `Data`, but a slice (what a
        // caller gets from `prefix`/`dropFirst`) carries the parent's indices,
        // and subtracting from 0 there would over-count by the slice's origin.
        return data.distance(from: data.startIndex, to: newline) + 1
    }

    /// Current byte size of the session JSONL, or nil when the file is not
    /// reachable (SSH remote / not yet flushed). Used to snapshot the launch
    /// offset at bg-task detection time so `reconcileCompletedBackgroundTasks`
    /// can scan from a tight lower bound instead of a fixed-size tail.
    ///
    /// Distinguishes three failure modes so a regression doesn't hide as the
    /// documented "not flushed yet" path:
    /// 1. `path == nil` — caller short-circuited (SSH remote / no session id).
    ///    Quiet, expected.
    /// 2. `fileReadNoSuchFile` — race between `sessionJSONLPath`'s
    ///    `fileExists` probe and us. Expected/recoverable, debug log.
    /// 3. Any other `attributesOfItem` failure (EPERM/EACCES/EIO) OR a
    ///    `.size` attribute that can't be bridged to `UInt64` — both
    ///    are unexpected; warn so they surface in the unified log.
    ///
    /// In all failure modes the call site falls through to `?? 0`, meaning
    /// "scan from the file start on the next pass" — over-scanning is
    /// preferred over silently freezing the wrong hourglass.
    private static func jsonlFileSize(path: String?) -> JSONLByteOffset? {
        guard let path else { return nil }
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: path)
        } catch CocoaError.fileReadNoSuchFile {
            logger.debug("[bg] jsonlFileSize: file vanished path=\(path, privacy: .private)")
            return nil
        } catch {
            logger.warning("[bg] jsonlFileSize I/O error: \(error.localizedDescription, privacy: .public) path=\(path, privacy: .private)")
            return nil
        }
        guard let size = attrs[.size] as? JSONLByteOffset else {
            // Bridge to UInt64 fails only on a Foundation API regression —
            // log so it doesn't masquerade as "file not flushed yet".
            logger.warning("[bg] jsonlFileSize: .size attribute missing or unbridgeable path=\(path, privacy: .private)")
            return nil
        }
        return size
    }

    /// Safety margin subtracted from the captured launch offset to absorb the
    /// fast-completion race: a very short bg task can be launched, completed,
    /// and have its `<task-notification>` flushed BEFORE Swift gets around to
    /// processing the `assistant` io_message that started it. Without the
    /// margin the captured offset would lie past the marker and a reconcile
    /// scan would miss it, leaving the hourglass stuck. 1 MB covers many
    /// hundreds of typical assistant + tool_result + queue-operation lines,
    /// so the scan window always reaches back past the launch even under
    /// heavy CLI write activity.
    private static let bgScanSafetyMarginBytes: JSONLByteOffset = 1 * 1024 * 1024

    /// Detect `tool_use` blocks whose call kicked off a background task
    /// (Bash with `run_in_background:true`, or Agent with same flag).
    /// We only inspect the final `assistant` io_message — for stream_event
    /// content_block_start the `input` field is typically empty (input arrives
    /// over later content_block_delta `input_json_delta` events), so the
    /// `run_in_background` flag isn't observable there. The assistant message
    /// fires within a few hundred ms of the tool call, which is plenty fast
    /// for a between-turns indicator.
    private func detectBackgroundTaskLaunch(in ioMsg: [String: Any]) {
        guard ioMsg["type"] as? String == "assistant",
              let assistantMsg = ioMsg["message"] as? [String: Any],
              let content = assistantMsg["content"] as? [[String: Any]]
        else { return }

        // Snapshot JSONL size once per assistant message — a single message can
        // launch several bg tools (rare but possible) and they share this
        // lower bound. Subtract `bgScanSafetyMarginBytes` to absorb the
        // fast-completion race documented on that constant: without the margin
        // a reconcile scan starts AFTER the completion marker and never sees
        // it. Including a few extra MB of JSONL in the scan is harmless —
        // `jsonlTailHasCompletion` looks for `<tool-use-id>X</tool-use-id>`,
        // an angle-bracket tag wrapper that the CLI only emits in
        // `queue-operation`/synthetic-user lines (completion). The assistant
        // launch line itself writes the id as the JSON field `"id":"toolu_…"`
        // (no tag wrapper), so including it in the scan window cannot
        // false-match. Verified against live session JSONLs.
        let rawSize = Self.jsonlFileSize(path: sessionJSONLPath()) ?? 0
        let launchOffset: JSONLByteOffset = rawSize > Self.bgScanSafetyMarginBytes
            ? rawSize - Self.bgScanSafetyMarginBytes
            : 0
        var added: [String] = []
        var skippedHistoric = 0
        for block in content {
            guard let id = block["id"] as? String,
                  Self.isBackgroundLaunchBlock(block)
            else { continue }
            // Historic replay guard — see `historicToolUseIds` for why.
            if historicToolUseIds.contains(id) {
                skippedHistoric += 1
                continue
            }
            // Only insert on first sight: re-inserting would replace a
            // smaller (safer) launch offset with a larger one — possibly one
            // that's past this id's completion marker — and the reconcile scan
            // would miss it. The `== nil` guard is therefore an invariant,
            // not an optimization.
            if pendingBackgroundTaskIds[id] == nil {
                pendingBackgroundTaskIds[id] = launchOffset
                added.append(id)
            }
        }
        if skippedHistoric > 0 {
            logger.debug("[bg] skipped historic replays count=\(skippedHistoric, privacy: .public)")
        }
        if !added.isEmpty {
            // `notice`, like every other [bg] line that RECORDS A DECISION
            // (launch, cleared, purged, ack-mapped): `info` lives only in an
            // in-memory ring buffer, so those records survive exactly as long
            // as nobody needs them — which is the wrong property for a
            // subsystem whose failure mode is silent staleness. Issue #132
            // was investigated soon enough to still quote its `info` lines;
            // the next one will not necessarily be, and that is the case
            // this level change is for. Volume is a handful of lines per bg
            // task. The skip/no-op lines stay `debug`; they say nothing
            // happened.
            logger.notice("[bg] launch +\(added.count, privacy: .public) ids=\(added.joined(separator: ","), privacy: .public) offset=\(launchOffset, privacy: .public) rawSize=\(rawSize, privacy: .public) pending=\(self.pendingBackgroundTaskIds.count, privacy: .public)")
            refreshWaitingState()
        }
    }

    /// Detect `TaskStop` tool_use blocks and purge the matching pending bg
    /// launch. The CLI's kill path does NOT emit a `<task-notification>` /
    /// `<tool-use-id>` completion marker (natural completion does), so the
    /// JSONL reconcile in `reconcileCompletedBackgroundTasks` never sees
    /// these — without this live-stream path the hourglass sticks until
    /// Canopy restart. Mirrors `detectBackgroundTaskLaunch`: only the final
    /// `assistant` io_message is inspected (`stream_event` content_block_start
    /// typically has empty `input`, so `task_id` isn't observable there).
    /// Like `detectBackgroundTaskLaunch`, does not gate on
    /// `parent_tool_use_id` — TaskStops from any turn (including a
    /// subagent) must clear the matching pending launch.
    private func detectTaskStopLaunch(in ioMsg: [String: Any]) {
        guard ioMsg["type"] as? String == "assistant",
              let assistantMsg = ioMsg["message"] as? [String: Any],
              let content = assistantMsg["content"] as? [[String: Any]]
        else { return }

        for block in content {
            guard block["type"] as? String == "tool_use",
                  block["name"] as? String == "TaskStop"
            else { continue }
            let input = block["input"] as? [String: Any] ?? [:]
            guard let taskId = input["task_id"] as? String, !taskId.isEmpty else {
                logger.warning("[bg] TaskStop tool_use missing/empty task_id — CLI shape drift? keys=\(Array(input.keys).joined(separator: ","), privacy: .public)")
                continue
            }
            purgePendingByTaskId(taskId, reason: "TaskStop tool_use")
        }
    }

    /// Reverse-lookup `bgTaskIdMap` for `taskId` and drop the matching
    /// entry from both the map and `pendingBackgroundTaskIds`. Also finishes
    /// a matching bg-Agent subagent row via `completeIfPresent` so the
    /// activity list checkmark lands on the kill, not the parent turn's
    /// `result` (see issue #91). No-op (debug log) when no mapping exists —
    /// expected for TaskStops of tasks this shim never launched, or launches
    /// whose ack arrived before we started tracking. Always refreshes waiting
    /// state on a successful purge so the hourglass drops in the same turn
    /// as the kill.
    private func purgePendingByTaskId(_ taskId: String, reason: String) {
        guard let entry = bgTaskIdMap.first(where: { $0.value == taskId }) else {
            logger.debug("[bg] TaskStop no-mapping taskId=\(taskId, privacy: .public) reason=\(reason, privacy: .public)")
            return
        }
        let toolUseId = entry.key
        bgTaskIdMap.removeValue(forKey: toolUseId)
        pendingBackgroundTaskIds.removeValue(forKey: toolUseId)
        let subagentTransitioned = subagentTracker.completeIfPresent(id: toolUseId, at: Date())
        if subagentTransitioned {
            statusBarData?.subagents = subagentTracker.rows
        }
        logger.notice("[bg] TaskStop purged taskId=\(taskId, privacy: .public) toolUseId=\(toolUseId, privacy: .public) reason=\(reason, privacy: .public) remaining=\(self.pendingBackgroundTaskIds.count, privacy: .public) subagentTransitioned=\(subagentTransitioned, privacy: .public)")
        refreshWaitingState()
    }

    /// Drop pending launches whose `tool_result` is an error: a permission
    /// denial, a hook block or a failed auto mode check means the command never
    /// ran, so neither a completion marker nor a `TaskStop` will ever clear it.
    /// An error that still carries a task id did start something and stays.
    private func dropFailedLaunches(in content: [[String: Any]]) {
        var dropped: [String] = []
        var subagentTransitioned = false
        for block in content {
            guard block["type"] as? String == "tool_result",
                  block["is_error"] as? Bool == true,
                  let id = block["tool_use_id"] as? String,
                  pendingBackgroundTaskIds[id] != nil,
                  Self.extractLaunchAckTaskId(Self.extractToolResultText(block)) == nil
            else { continue }
            pendingBackgroundTaskIds.removeValue(forKey: id)
            bgTaskIdMap.removeValue(forKey: id)
            if subagentTracker.completeIfPresent(id: id, at: Date()) { subagentTransitioned = true }
            dropped.append(id)
        }
        guard !dropped.isEmpty else { return }
        if subagentTransitioned { statusBarData?.subagents = subagentTracker.rows }
        logger.notice("[bg] launch failed, dropped ids=\(dropped.joined(separator: ","), privacy: .public) remaining=\(self.pendingBackgroundTaskIds.count, privacy: .public)")
        refreshWaitingState()
    }

    /// Process top-level `user` io_messages that carry `tool_result` blocks.
    /// Two jobs: (1) capture the CLI `task_id` from a bg-launch ack so
    /// `bgTaskIdMap` can reverse-lookup later TaskStops; (2) safety-net
    /// purge on TaskStop tool_result text in case the tool_use observation
    /// was lost (shim replay race). Subagent-scope tool_results are
    /// ignored: the reverse-lookup map is load-bearing only for
    /// `TaskStop` kills (whose completion markers never appear in the
    /// JSONL, unlike natural completion), and TaskStops from subagents
    /// are rare enough that adding subagent-side ack seeding here would
    /// just churn state for no observed use case. If a subagent-issued
    /// TaskStop ever reproduces the sticky-hourglass symptom, drop this
    /// gate then. Plain-string `message.content` (a normal user prompt)
    /// is also a no-op: only the array-of-blocks shape carries
    /// tool_results.
    private func processUserToolResults(_ ioMsg: [String: Any]) {
        guard let userMsg = ioMsg["message"] as? [String: Any],
              let content = userMsg["content"] as? [[String: Any]]
        else { return }
        // Before the subagent gate: a subagent's launches are pending too.
        dropFailedLaunches(in: content)
        // JSON `null` deserializes as NSNull — use `is String` so a top-level
        // message carrying `"parent_tool_use_id": null` is not skipped.
        if ioMsg["parent_tool_use_id"] is String { return }

        // Hoisted out of the loop: `refreshWaitingState()` also arms and tears
        // down the idle backstop, so calling it per block would churn timer
        // state on a message carrying several acks. Same shape as
        // `detectBackgroundTaskLaunch`'s `added` flag.
        var ackRegistered = false
        for block in content {
            guard block["type"] as? String == "tool_result" else { continue }
            let text = Self.extractToolResultText(block)

            // Ack-registration path: an async Agent launched WITHOUT an
            // explicit `run_in_background` key never reached
            // `detectBackgroundTaskLaunch`, so this ack is the first and only
            // notice we get that a background task exists. Register it here,
            // then fall through to the mapping below as if it had been seen
            // at launch. See `isAsyncAgentLaunchAck` for why the ack — and
            // not the absent key — is the signal.
            //
            // The offset is captured now rather than at launch, and the
            // quantity that makes that safe is BYTES, not elapsed time —
            // bytes are what the margin is denominated in. Measured over
            // ~2,300 launch→ack pairs, the JSONL written between a launch
            // line and its ack tops out around 374 KB — median a few KB,
            // measured twice with slightly different pair endpoints, which
            // is why only the maximum is quoted — with no sample anywhere
            // near `bgScanSafetyMarginBytes` (1 MB). Elapsed time is the
            // wrong bound and has a long tail — median 8 ms, p90 ≈ 2 s,
            // minutes at worst when a launch waits on a permission prompt —
            // so a time-based argument here would be reassuring and useless.
            if let toolUseId = block["tool_use_id"] as? String,
               pendingBackgroundTaskIds[toolUseId] == nil,
               Self.isAsyncAgentLaunchAck(text),
               // **The id must belong to an Agent launch we actually saw.**
               // The ack text alone is not enough: any tool_result can begin
               // with that sentence, and three real cases already exist in
               // local logs — Bash `grep` output quoting it while searching
               // these very JSONLs. Without this check each one pends an id
               // that no completion marker will ever clear, i.e. a permanent
               // hourglass, which is the exact failure the absent-key
               // approach was rejected for. `SubagentTracker` only ever
               // creates a row from an `Agent`/`Task` `tool_use`, so asking
               // it supplies the tool-name check and keeps the two sides
               // agreeing about which ids exist. (They agree on existence,
               // not on state: this accepts a finished row, the tracker
               // refuses to promote one.) It also quietly covers `Task`, the
               // pre-rename Agent, which `isBackgroundLaunchBlock` rejects
               // outright but the tracker accepts.
               //
               // **This line is untested and a reviewer proved it**: deleting
               // it leaves the probe fully green, because `processUserToolResults`
               // is a private instance method needing a live shim. Treat it
               // the way `BackgroundReconcileTrigger` says to treat the
               // `allowsBulkClear` guards — as a load-bearing line CI cannot
               // see removed, not as covered.
               subagentTracker.rows.contains(where: { $0.id == toolUseId }),
               // Same historic-replay gate as the launch path: on `--resume`
               // the CLI re-emits old tool_results, and registering one would
               // pend an id whose marker sits far below any scan window.
               !historicToolUseIds.contains(toolUseId)
            {
                let rawSize = Self.jsonlFileSize(path: sessionJSONLPath()) ?? 0
                pendingBackgroundTaskIds[toolUseId] = rawSize > Self.bgScanSafetyMarginBytes
                    ? rawSize - Self.bgScanSafetyMarginBytes
                    : 0
                logger.notice("[bg] ack-registered (async Agent, no run_in_background key) toolUseId=\(toolUseId, privacy: .public) rawSize=\(rawSize, privacy: .public) pending=\(self.pendingBackgroundTaskIds.count, privacy: .public)")
                ackRegistered = true
            }

            // Launch-ack path: only map ids we already tracked as pending
            // bg launches. A tool_result for an unrelated tool_use that
            // happens to contain similar wording must not seed the map.
            if let toolUseId = block["tool_use_id"] as? String,
               pendingBackgroundTaskIds[toolUseId] != nil {
                if let taskId = Self.extractLaunchAckTaskId(text) {
                    let previous = bgTaskIdMap[toolUseId]
                    if previous != taskId {
                        bgTaskIdMap[toolUseId] = taskId
                        logger.notice("[bg] ack-mapped toolUseId=\(toolUseId, privacy: .public) taskId=\(taskId, privacy: .public)")
                    }
                } else {
                    logger.warning("[bg] pending launch tool_result missing ack task_id — CLI wording drift? toolUseId=\(toolUseId, privacy: .public) textPrefix=\(text.prefix(80), privacy: .public)")
                }
            }

            // TaskStop-result safety net — redundant with
            // `detectTaskStopLaunch` in the common case, but survives a
            // lost tool_use observation.
            if let stoppedId = Self.extractStoppedTaskId(text) {
                purgePendingByTaskId(stoppedId, reason: "TaskStop tool_result")
            }
        }
        if ackRegistered { refreshWaitingState() }
    }

    /// True if `block` is a `tool_use` for `Bash` or `Agent` whose input
    /// has `run_in_background:true`. Static so `_SidebarLogicProbe` can test
    /// the predicate without spawning a shim.
    static func isBackgroundLaunchBlock(_ block: [String: Any]) -> Bool {
        guard block["type"] as? String == "tool_use" else { return false }
        let name = block["name"] as? String ?? ""
        guard name == "Bash" || name == "Agent" else { return false }
        let input = block["input"] as? [String: Any] ?? [:]
        return input["run_in_background"] as? Bool == true
    }

    /// True when a `tool_result`'s text is the CLI announcing that it just
    /// started an async Agent. This is the SECOND way a background launch is
    /// detected, and for a growing share of them the only one.
    ///
    /// `isBackgroundLaunchBlock` requires `input.run_in_background == true`,
    /// but the Agent tool's own description now tells callers that subagents
    /// run in the background by default and that `run_in_background: false`
    /// is the opt-out — so a caller that omits the flag still gets a
    /// background agent, with no such key in the launch block. (That is the
    /// tool description, not something confirmed against the CLI source; the
    /// corpus is consistent with it.) Measured 2026-08-10 over the ~2,330
    /// top-level session JSONLs in `~/.claude/projects`: 52 of ~2,312
    /// async-agent launches carry no key overall, and 31 of the 167 dated
    /// 2026-08-01…09. Denominators grow with the corpus — the ratios and the
    /// direction are what is meant to survive. The versions overlap heavily
    /// (10 of the 11 that produced a no-key launch also produced key-carrying
    /// ones), so this is a caller-shape difference no CLI upgrade resolves.
    /// Those launches got no hourglass, no TaskStop purge, and a subagent row
    /// that finished the moment its ack arrived.
    ///
    /// **The ack is the signal, not the absent key** — and the reason is the
    /// KIND of evidence, not a ratio. An ack is the CLI stating what it did;
    /// an absent key is an inference, and it has meant both things: 832
    /// FOREGROUND Agent launches also have no key, and a foreground agent
    /// never writes a completion marker, so registering on the absent key
    /// would hang a permanent hourglass on each. Do not lean on that 16:1
    /// (launches, not sessions — 10.6:1 there): those foreground launches are
    /// nearly all pre-July, and since July the same shape has run 37
    /// background to 2 foreground. The ratio has already inverted once, which
    /// is why the argument does not rest on it.
    ///
    /// Two things the ack is NOT: universal, and self-identifying. A third
    /// wording, `Spawned successfully.` + `agent_id:`, preceded it on CLI
    /// 2.1.7x–2.1.9x (52 launches, all key-carrying, so they were tracked
    /// anyway) — the string has already changed shape twice. And the sentence
    /// also occurs as ordinary tool DATA: 3 `tool_result`s in the top-level
    /// corpus begin with it without being an Agent launch (5 counting
    /// subagent transcripts), and every one of them is a `Bash` grep
    /// searching these very JSONLs. That is why the caller also corroborates
    /// the id against an observed Agent row — and why the `agentId:` clause
    /// above is not redundant with it: the row proves the id is an Agent's,
    /// never that the text is an ack.
    /// `nonisolated` because `SubagentTracker` is a plain value type and
    /// calls this: the class's inferred `@MainActor` isolation covers statics
    /// too, so a non-isolated caller cannot reach one. `extractToolResultText`
    /// is `nonisolated` for the same reason. Distinct from the runtime hazard
    /// on `wholeLinePrefixLength`, which is a closure literal aborting on a
    /// background queue and deliberately does NOT use this keyword.
    nonisolated static func isAsyncAgentLaunchAck(_ text: String) -> Bool {
        // Both halves are required, and the second is not belt-and-braces.
        // The opening sentence alone is satisfied by an AGENT whose own
        // report begins with it — an agent asked to analyse this very ack,
        // which is not hypothetical in a repo whose reviewers read these
        // logs. That case passes the caller's Agent-row corroboration too,
        // because it really is an Agent row, and a foreground agent writes
        // no completion marker: permanent hourglass. The id cannot separate
        // them either — a launch ack and a final report are both the
        // `tool_result` for the same `tool_use`. Only the shape can.
        //
        // Measured: all 2,318 real acks in the corpus (2,316 `Agent`, 2 the
        // pre-rename `Task`) carry an `agentId:` line, and the 3 false
        // positives — Bash greps quoting the sentence — carry none.
        // Residual, accepted: a report that reproduces the ack *verbatim*,
        // newline and id line included, still passes. Content-based
        // detection cannot do better than "quoting it in full is rare".
        text.hasPrefix("Async agent launched successfully")
            && text.contains("\nagentId: ")
    }

    /// Scan an io_message for `tool_use` blocks named `AskUserQuestion`,
    /// and also clear the AskUserQuestion flag when a new assistant turn
    /// begins (message_start stream_event). The latter handles the case
    /// where the user dismissed the answer panel via Escape and Claude
    /// started a new response without a fresh AskUserQuestion.
    private func detectAskUserQuestion(in ioMsg: [String: Any]) {
        let ioType = ioMsg["type"] as? String
        var found = false
        var newTurnStart = false
        if ioType == "assistant",
           let assistantMsg = ioMsg["message"] as? [String: Any],
           let content = assistantMsg["content"] as? [[String: Any]] {
            for block in content {
                if block["type"] as? String == "tool_use",
                   block["name"] as? String == "AskUserQuestion" {
                    found = true
                    streamAskLine = AttentionLine.forRequest(toolName: "AskUserQuestion", inputs: block["input"])
                    // The stream's block start already raised the flag with no question text.
                    if lastAssistantHadAskUserQuestion { refreshAskingState() }
                    break
                }
            }
        } else if ioType == "stream_event",
                  let event = ioMsg["event"] as? [String: Any] {
            let evType = event["type"] as? String
            if evType == "content_block_start",
               let block = event["content_block"] as? [String: Any],
               block["type"] as? String == "tool_use",
               block["name"] as? String == "AskUserQuestion" {
                found = true
            } else if evType == "message_start" {
                newTurnStart = true
                streamAskLine = nil
            }
        }
        if newTurnStart && lastAssistantHadAskUserQuestion {
            // Stale flag from the previous turn — clear so the icon
            // returns to the thinking flower for THIS turn (and we'll
            // re-set it if the new turn also calls AskUserQuestion).
            lastAssistantHadAskUserQuestion = false
            refreshAskingState()
        }
        if found && !lastAssistantHadAskUserQuestion {
            lastAssistantHadAskUserQuestion = true
            // Immediately reflect — CLI won't emit `result` until the user
            // picks an answer, so waiting for that would never trigger the
            // raised-hand icon.
            refreshAskingState()
        }
    }

    /// The current turn's main-conversation text blocks, by message id, for `turn_done`.
    private var turnTextBlocks: [(id: String, texts: [String])] = []
    /// The prompt that started the current turn, for `turn_done`.
    private var turnPrompt: String?
    /// The last main-conversation `assistant` frame's `error` this turn, for `turn_done`'s failure.
    private var turnAssistantError: String?
    /// This turn was already reported as `turn_interrupted`; cleared when the next turn starts.
    private var turnInterruptRecorded = false

    /// `turn_interrupted` for the turn in flight, once. A turn is in flight from
    /// `isWorking` rising, or from a control send not yet echoed, to its `result`.
    func recordTurnInterrupted(_ reason: ControlEvent.InterruptReason) {
        guard isWorking || controlTurnReplyId != nil, !turnInterruptRecorded else { return }
        turnInterruptRecorded = true
        // The CLI is gone, and with it the ones it had not read yet.
        ControlEventLog.shared.record(.turnInterrupted, session: boundSession, replyId: controlTurnReplyId,
                                      replyIds: Self.turnReplyIds(started: controlTurnReplyId, joined: joiningReplies.replyIds),
                                      prompt: turnPrompt, reason: reason.rawValue)
    }

    /// `replyIds` of a turn: nil unless a message was handed over while it ran.
    nonisolated static func turnReplyIds(started: String?, joined: [String]) -> [String]? {
        joined.isEmpty ? nil : [started].compactMap { $0 } + joined
    }

    /// The prompt in a live `user` echo, the same rule `history` applies to the transcript.
    nonisolated static func livePrompt(_ ioMsg: [String: Any]) -> String? {
        guard ioMsg["parent_tool_use_id"] as? String == nil, ioMsg["isSynthetic"] as? Bool != true,
              case .prompt(let text) = ClaudeSessionHistory.classifyUserRecord(ioMsg) else { return nil }
        return text
    }

    private func collectTurnText(_ ioMsg: [String: Any]) {
        guard let frame = Self.mainTurnText(ioMsg) else { return }
        turnAssistantError = ioMsg["error"] as? String
        turnTextBlocks = ControlEvent.appendingTurnText(turnTextBlocks, id: frame.id, texts: frame.texts)
    }

    /// The text blocks of a main-conversation `assistant` frame; nil for any other frame, a subagent's included.
    nonisolated static func mainTurnText(_ ioMsg: [String: Any]) -> (id: String, texts: [String])? {
        guard ioMsg["type"] as? String == "assistant",
              ioMsg["parent_tool_use_id"] as? String == nil,
              let message = ioMsg["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return nil }
        let texts = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return (message["id"] as? String ?? "", texts)
    }

    /// Track CLI working state from io_message events flowing to webview.
    /// Message structure: {type:"from-extension", message:{type:"io_message", message:{type:"assistant"|"result"|...}}}
    func trackWorkingState(_ message: [String: Any]) {
        guard message["type"] as? String == "from-extension",
              let nested = message["message"] as? [String: Any],
              nested["type"] as? String == "io_message",
              let ioMsg = nested["message"] as? [String: Any],
              let ioType = ioMsg["type"] as? String
        else { return }
        // A frame reviving a stale session re-decides now; every frame would flood the main queue.
        let wasStale = Date().timeIntervalSince(lastSessionActivityAt) >= SleepGuardPolicy.staleAfter
        lastSessionActivityAt = Date()
        if wasStale { SleepGuard.reevaluateActive() }

        switch ioType {
        case "assistant", "stream_event":
            collectTurnText(ioMsg)
            detectAskUserQuestion(in: ioMsg)
            detectBackgroundTaskLaunch(in: ioMsg)
            detectTaskStopLaunch(in: ioMsg)
            todoTracker.observe(ioMsg)
            // A background subagent's frames keep arriving after the main
            // turn's `result`, and only the next main `result` clears
            // `isWorking`: the session looked busy for hours, so
            // send_message stayed queued (CLI 2.1.345, measured).
            if Self.isMainConversationMessage(ioMsg) { isWorking = true } else { lastSubagentFrameAt = Date() }
        case "conversation_reset":
            // `/clear` (CC 2.1.353).
            todoTracker = TodoTracker()
        case "user":
            let echo = joiningReplies.echo(uuid: ioMsg["uuid"] as? String, turnInFlight: isWorking || turnPrompt != nil || controlTurnReplyId != nil)
            if case .startedTurn(let replyId) = echo { controlTurnReplyId = replyId }
            // `prompt` stays the one that started the turn.
            if echo != .joined, let prompt = Self.livePrompt(ioMsg) { turnPrompt = prompt }
            todoTracker.observe(ioMsg)
            if let awaited = awaitedStart, Self.echoes(awaited.text, ioMsg) { confirmAwaitedStart() }
            processUserToolResults(ioMsg)
        case "result":
            // Capture before the `isWorking` gate: an immediate API error can
            // land `result` while `isWorking` is still false, and the control
            // turn must finish then too.
            let finalText = ioMsg["result"] as? String
            latestReplyText = finalText ?? ""
            boundSession?.attentionLine = AttentionLine.forTurnEnd(finalText: finalText)
            attentionLineIsRequest = false
            let finishedControlReply = controlTurnReplyId
            let joinedReplies = joiningReplies.takeJoined()
            turnEndedAt = Date()
            for replyId in [controlTurnReplyId].compactMap({ $0 }) + joinedReplies {
                controlFinishedReplyId = replyId
                controlFinishedTexts[replyId] = finalText ?? ""
                controlFinishedOrder.append(replyId)
                while controlFinishedOrder.count > 32 {
                    let old = controlFinishedOrder.removeFirst()
                    controlFinishedTexts.removeValue(forKey: old)
                }
            }
            controlTurnReplyId = nil
            if isWorking {
                isWorking = false
                postTaskCompletedNotification(finalText: finalText)
            }
            // A foreground subagent is over by now; a background one's later frames stamp it again.
            lastSubagentFrameAt = .distantPast
            // Backstop: the turn has finished either way, so nothing should
            // still be treating a reply as in flight. The ordinary path
            // already cleared this the moment `isWorking` flipped true.
            // Also cancels the watchdog so it can't fire later.
            endPhoneReplyFlight()
            confirmAwaitedStart()
            // If the turn ended without any AskUserQuestion permission
            // request being tracked, the `tool_use`-stream-derived
            // `lastAssistantHadAskUserQuestion` flag is orphaned — e.g. user
            // pressed Stop and the extension sent `cancel_request` before
            // the corresponding `tool_permission_request` ever reached us,
            // so neither lifecycle path could clear it. Drop it now so the
            // hand icon doesn't linger until the next user message. When a
            // permission request IS tracked, leave the flag alone — the
            // user is genuinely being asked.
            if pendingAskUserQuestionRequestIds.isEmpty {
                lastAssistantHadAskUserQuestion = false
            }
            refreshAskingState()
            // Every main-conversation turn, typed on the Mac, the phone or the control API.
            let failure = ControlEvent.TurnFailure.of(result: ioMsg, assistantError: turnAssistantError)
            let turn = ControlEvent.turnReply(blocks: turnTextBlocks.flatMap(\.texts), result: finalText ?? "")
            turnTextBlocks = []
            ControlEventLog.shared.record(.turnDone, session: boundSession, state: controlStateWire,
                                          replyId: finishedControlReply,
                                          replyIds: Self.turnReplyIds(started: finishedControlReply, joined: joinedReplies), text: turn.text, addressedTo: turn.addressedTo,
                                          prompt: turnPrompt, failure: failure)
            todoTracker.endTurn(failed: failure != nil)
            turnPrompt = nil
            turnAssistantError = nil
        default:
            break
        }
    }

    // MARK: - Status Bar Data Extraction

    /// Extract usage/cost/model data from CLI events into `statusBarData`.
    private func extractStatusData(_ message: [String: Any]) {
        guard let data = statusBarData else { return }
        guard message["type"] as? String == "from-extension",
              let nested = message["message"] as? [String: Any]
        else { return }

        // Intercept usage_update requests from extension → webview
        if let request = nested["request"] as? [String: Any],
           request["type"] as? String == "usage_update",
           let utilization = request["utilization"] as? [String: Any]
        {
            rateLimitAccount?.update(from: utilization)
            return
        }

        // io_message events from CLI
        guard nested["type"] as? String == "io_message",
              let ioMsg = nested["message"] as? [String: Any],
              let ioType = ioMsg["type"] as? String
        else { return }

        if subagentTracker.observe(ioMsg, now: Date()) {
            data.subagents = subagentTracker.rows
        }

        switch ioType {
        case "rate_limit_event":
            let next = RateLimitHit.next(current: data.limitHit, signal: RateLimitHit.signal(from: ioMsg))
            if data.limitHit != next {
                logger.notice("rate limit hit: \(next?.limitType ?? "cleared", privacy: .public)")
                data.limitHit = next
            }
        case "system":
            // `subtype` and a non-empty `model` are both required because the
            // CLI emits `system` frames under several subtypes (status,
            // hook_started, task_notification, …) and only `init` carries the
            // resolved model. Canopy also synthesises a `subtype: "status"`
            // frame of its own when it patches `launch_claude` — that one
            // travels outbound via `sendToWebView` and cannot reach this
            // branch, so it is precedent for the shape rather than a hazard
            // this guard defends against.
            //
            // NOTE: nothing probe-tests that the CLI's `init` frame actually
            // arrives here — the probe only reaches the pure
            // `mainModelUsage`. The dependency is real: if it never arrives,
            // `cliResolvedModel` stays empty and every lookup misses. The
            // evidence it does is the CLI's documented event list (`system`
            // is one of the types the extension forwards verbatim as
            // io_message, see the Protocol notes in CLAUDE.md) plus the
            // captures on `mainModelUsage`.
            if ioMsg["subtype"] as? String == "init",
               let model = ioMsg["model"] as? String, !model.isEmpty
            {
                cliResolvedModel = model
            }
            Self.applyCompaction(ioMsg, to: data)

        case "stream_event":
            guard let event = ioMsg["event"] as? [String: Any],
                  let eventType = event["type"] as? String
            else { return }

            if eventType == "message_start" {
                // Clear compact indicator on next API call (fresh context reported)
                data.clearCompactIndicator()
                requestUsageUpdate()
                outputRateStart = nil
                outputRateSawThinking = false
            }

            // Neither `message_start` block in this branch is gated on
            // `isMainConversationMessage`, unlike the `assistant` branch
            // below. The CLI's stream-json writer hardcodes
            // `parent_tool_use_id: null` on every `stream_event` frame, and
            // subagent traffic is routed out as `assistant` / `user` frames
            // instead — a subagent-tagged `stream_event` does not exist
            // (verified in CLI 2.1.217). A guard here would be inert.
            //
            // Do not add one "for safety". The failure it would create is
            // worse than the one it prevents: if a future CLI stamped a
            // non-null `parent_tool_use_id` on MAIN-loop `stream_event` frames
            // too, the guard would reject every `message_start` and
            // `contextUsed` would stop updating — while the `result` branch
            // keeps writing `contextMax`, so `StatusBarView`'s `hasContext`
            // stays true and the bar renders a frozen, plausible-looking
            // number instead of failing visibly. See issue #106.
            //
            // #108 deliberately does NOT read the `data.model` write below
            // for the context-meter lookup — see `mainModelUsage` — so this
            // branch and the `result` branch stay independent, and the
            // frozen-number reasoning above still describes what a guard
            // here would actually cause.
            if eventType == "message_start",
               let msg = event["message"] as? [String: Any]
            {
                // Model name (raw ID; read by the roster and control protocol)
                if let model = msg["model"] as? String {
                    data.model = model
                }
                // Context usage from message_start (current context at API call time)
                if let usage = msg["usage"] as? [String: Any] {
                    let input = usage["input_tokens"] as? Int ?? 0
                    let cacheCreate = usage["cache_creation_input_tokens"] as? Int ?? 0
                    let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                    data.contextUsed = input + cacheCreate + cacheRead
                }
            }

            // Output rate: `message_delta` carries the request's cumulative
            // `output_tokens`, so the rate is known once per request, at its end.
            if eventType == "content_block_start",
               let blockType = (event["content_block"] as? [String: Any])?["type"] as? String
            {
                if blockType == "thinking" || blockType == "redacted_thinking" {
                    outputRateSawThinking = true
                } else if outputRateStart == nil {
                    outputRateStart = Date()
                }
            }
            if eventType == "message_delta", let start = outputRateStart {
                outputRateStart = nil
                if let usage = event["usage"] as? [String: Any],
                   let rate = Self.outputTokensPerSecond(
                       usage: usage, sawThinking: outputRateSawThinking,
                       seconds: Date().timeIntervalSince(start))
                {
                    data.outputTokensPerSecond = rate
                }
            }

        case "result":
            if let modelUsage = ioMsg["modelUsage"] as? [String: Any] {
                if let usage = Self.mainModelUsage(modelUsage: modelUsage, mainModel: cliResolvedModel) {
                    // maxOutputTokens still comes from here: the mod has no such field.
                    if !contextMaxFromBridge {
                        data.contextMax = usage.contextWindow
                        UserDefaults.standard.set(usage.contextWindow, forKey: Self.contextMaxKey(workingDirectory))
                    }
                    data.maxOutputTokens = usage.maxOutputTokens
                    UserDefaults.standard.set(usage.maxOutputTokens, forKey: Self.maxOutputTokensKey(workingDirectory))
                } else {
                    // Leaving the previous values in place is the deliberate
                    // choice — see `mainModelUsage`, which also records what
                    // it costs. Warn so a silent CLI rename is discoverable in
                    // the unified log rather than only as a percentage
                    // climbing against a stale denominator (or, on a directory
                    // with no cache, a meter that never appears).
                    //
                    // "no usable entry" covers every way the lookup returns
                    // nil — model not yet known, key absent, value not a
                    // dictionary, no positive `contextWindow`. Naming only
                    // the key-absent case would contradict the key list
                    // printed beside it in the others.
                    //
                    // Scope of the claim above: this catches a renamed model
                    // id or a renamed `contextWindow`. Two renames stay
                    // silent — `modelUsage` ITSELF (falls out of the
                    // enclosing `if let`) and `maxOutputTokens` (the `?? 0`
                    // returns a hit, and the only symptom is every threshold
                    // degrading to `.unknown`). Both gaps are unaddressed.
                    logger.warning(
                        "no usable modelUsage entry for main model \"\(self.cliResolvedModel, privacy: .public)\"; context limits left unchanged (keys: \(modelUsage.keys.sorted().joined(separator: ", "), privacy: .public))"
                    )
                }
            }
            // Refresh VCS branch (user may have switched branches during session)
            // Dispatch to background to avoid blocking main thread with subprocess calls
            //
            // The branch is read from where the session IS, not from where it
            // started: `EnterWorktree` moves the CLI's cwd mid-session, and
            // `workingDirectory` is `let`. Reading the frozen directory left
            // the sidebar and pane header naming the branch the session had
            // just left — on exactly the workflow the branch label was added
            // for, where the user opens a session at the repo root and then
            // asks the agent to move into a worktree.
            let dir = workingDirectory
            // The lookup is already resolved and cached here, so this site
            // injects it rather than re-running `jsonlPath` off-main.
            let logPath = sessionJSONLPath()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let effective = Self.branchDirectory(
                    jsonlPath: logPath, workingDirectory: dir
                )
                let vcsInfo = Self.detectVCSInfo(at: effective)
                DispatchQueue.main.async {
                    // Assign on the nil branch too — see the init-time refresh
                    // for why an early return here would strand a branch name
                    // the session has since left.
                    self?.statusBarData?.vcsType = vcsInfo?.type ?? .unknown
                    self?.statusBarData?.gitBranch = vcsInfo?.branch ?? ""
                }
            }
            checkForRemovedFolder()
            // Refresh rate limits after each turn
            requestUsageUpdate()

        case "user":
            requestUsageUpdate()

        case "assistant":
            requestUsageUpdate()
            // Update contextUsed to include output_tokens (matches CC popup: input + cache_creation + cache_read + output)
            if Self.isMainConversationMessage(ioMsg),
               let msg = ioMsg["message"] as? [String: Any],
               let usage = msg["usage"] as? [String: Any]
            {
                let input = usage["input_tokens"] as? Int ?? 0
                let cacheCreate = usage["cache_creation_input_tokens"] as? Int ?? 0
                let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                let output = usage["output_tokens"] as? Int ?? 0
                data.contextUsed = input + cacheCreate + cacheRead + output
            }

        default:
            break
        }
    }

    /// Non-thinking output tokens per second for one API request, rounded, from its
    /// `message_delta` usage; nil when there is nothing trustworthy to show. A request
    /// under 20 tokens or 0.5 s (a one-line tool call streams in milliseconds) would read
    /// as noise, so it leaves the previous figure standing. So does a request that thought
    /// without reporting `output_tokens_details.thinking_tokens`: thinking time is never in
    /// `seconds`, so counting those tokens would inflate the rate by however much it thought.
    nonisolated static func outputTokensPerSecond(usage: [String: Any], sawThinking: Bool,
                                                  seconds: TimeInterval) -> Int? {
        guard let output = usage["output_tokens"] as? Int else { return nil }
        let thinking = (usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int
        if sawThinking, thinking == nil { return nil }
        let tokens = output - (thinking ?? 0)
        guard tokens >= 20, seconds >= 0.5 else { return nil }
        return Int((Double(tokens) / seconds).rounded())
    }

    /// A compaction marker. The CLI sends it as `type: "system"`, `subtype: "compact_boundary"`;
    /// a `case "compact_boundary"` on the type never ran.
    static func isCompactBoundary(_ ioMsg: [String: Any]) -> Bool {
        ioMsg["type"] as? String == "system" && ioMsg["subtype"] as? String == "compact_boundary"
            && isMainConversationMessage(ioMsg)
    }

    /// On a compaction marker, sets the meter to the CLI's `post_tokens` (0 when absent) and raises the ↻ indicator.
    static func applyCompaction(_ ioMsg: [String: Any], to data: StatusBarData) {
        guard isCompactBoundary(ioMsg) else { return }
        let post = (ioMsg["compact_metadata"] as? [String: Any])?["post_tokens"] as? Int
        data.resetContext(to: post ?? 0)
    }

    /// True when an io_message belongs to the main conversation rather than a
    /// subagent's or skill's nested turn. These reach us as the CLI's
    /// `agent_progress` / `skill_progress` events, which its stream-json writer
    /// re-emits as `assistant` / `user` frames with `parent_tool_use_id` set —
    /// NOT via the `--forward-subagent-text` flag, which Canopy does not pass
    /// (don't conclude the guard is dead from that flag's absence). Such a
    /// frame's `usage` describes the SUBAGENT's context, so letting it reach
    /// the status bar would make the meter dive mid-turn and snap back at turn
    /// end.
    ///
    /// Not `stream_event` (hardcoded `null` there — see the comment in that
    /// branch) and not `result` (the emitted frame has no such field at all,
    /// so a subagent-tagged `result` cannot exist).
    ///
    /// The key is absent on some frames and present-but-JSON-`null` on others,
    /// and `null` bridges to `NSNull` rather than `nil` — hence two checks.
    ///
    /// `requestUsageUpdate()` is left outside the guard: it runs on all
    /// traffic, subagent included.
    ///
    /// Static so `_SidebarLogicProbe` can test the predicate without spawning
    /// a shim.
    static func isMainConversationMessage(_ ioMsg: [String: Any]) -> Bool {
        let parentToolUseId = ioMsg["parent_tool_use_id"]
        return parentToolUseId == nil || parentToolUseId is NSNull
    }

    /// The `result` event's `modelUsage` entry for the main conversation's
    /// model, or `nil` when the map has no usable entry under that name.
    ///
    /// `modelUsage` is a process-global accumulator in the CLI: it carries an
    /// entry for every model the session touched, subagents included. The
    /// previous implementation took the widest `contextWindow` in the map,
    /// which is only correct while the main model is the widest thing in the
    /// session. Measured against CLI 2.1.217 — a Haiku main session
    /// (`--model haiku`) with one Opus subagent produces:
    ///
    ///     claude-haiku-4-5-20251001   contextWindow 200_000    maxOutputTokens 32_000
    ///     claude-opus-4-8[1m]         contextWindow 1_000_000  maxOutputTokens 64_000
    ///
    /// Both models cap to the same 20,000 output reserve, so the error is
    /// carried entirely by the window: `compactionWindow` became 967,000
    /// against a true 167,000. The meter read 5.8× optimistic — ~17% at a true
    /// 100% of the CLI's compact level. (100% of that level is not a promise
    /// that compaction is imminent; `StatusBarData.compactionWindow` lists the
    /// cases where the two diverge.) Issue #108.
    ///
    /// **`mainModel` must be the CLI's own resolved model string — the
    /// `system` / `init` event's `model`, tracked in `cliResolvedModel` — and
    /// NOT `StatusBarData.model`.** The two are different strings in the
    /// configuration Canopy ships by default, and only the first one keys
    /// `modelUsage`. Measured across nine captures against CLI 2.1.217 (the
    /// two rows below are the disagreements; the other seven agreed). These
    /// are capture-harness invocations — a local Canopy session passes the
    /// model as `ANTHROPIC_MODEL` rather than `--model`, so read the first row
    /// as "no model selected":
    ///
    ///                             init.model            message_start.model  modelUsage key
    ///     no --model (default)    claude-opus-4-8[1m]   claude-opus-4-8      claude-opus-4-8[1m]
    ///     --model 'opus[1m]'      claude-opus-4-8[1m]   claude-opus-4-8      claude-opus-4-8[1m]
    ///
    /// `init.model` matched the key in 9 of 9; `message_start.model` in 7 of
    /// 9. Neither miss is exotic: `LauncherView` offers an empty model
    /// selection AND an explicit `opus[1m]`, and the spawn code only sets
    /// `CLAUDE_CODE_DISABLE_1M_CONTEXT` when `customApi == nil` AND a model
    /// was explicitly chosen AND it contains "opus" AND it lacks `[1m]` — so
    /// both of those selections go down the `[1m]` path, and the lookup would
    /// miss on every turn. On a directory with no cached pair that hides the
    /// meter completely; on one with a cache, see the degradation note below.
    ///
    /// What the suffix means is settled only in the negative: it does NOT
    /// mark "this entry is a subagent's". An earlier revision claimed exactly
    /// that, inferred from captures that all happened to pass `--model`, and
    /// it was wrong. Do not replace it with the equally tempting "it marks a
    /// resolved 1M tier" — the `opusMain` fixture in the probe is a bare key
    /// at a 1,000,000 window, which refutes that too. The captures establish
    /// which string to use; they do not explain the CLI's naming rule.
    ///
    /// `init` is also not a launch-only snapshot: the CLI re-emits it on a
    /// mid-session `/model` switch (measured — a `/model sonnet` turn emitted
    /// a second `init` carrying `claude-sonnet-5`, and `modelUsage` keyed the
    /// same), so this tracks the current model, which was the one property
    /// `message_start` was originally picked for. It tracks with a one-turn
    /// lag, though: `cliResolvedModel` moves at the new `init` while
    /// `contextMax` only moves at the following `result`, so the intervening
    /// turn is measured against the previous model's window.
    ///
    /// **Exact string match, deliberately — do not add suffix normalisation.**
    /// Stripping a trailing `[…]` tag would collapse `claude-opus-4-8` and
    /// `claude-opus-4-8[1m]` onto one bucket, and both can be present at once
    /// with different windows, so something would have to pick between them —
    /// exactly the widest-wins guess this function exists to remove. The bare
    /// id is not even a stable width on its own: it measured 1,000,000 with
    /// `CLAUDE_CODE_DISABLE_1M_CONTEXT` unset and 200,000 with it set, which
    /// is a second reason no rule over the string's shape can be trusted.
    /// With `init.model` as the source the normalisation is not needed in the
    /// first place: the string already carries whatever the CLI resolved.
    ///
    /// Returning `nil` writes nothing. On a directory opened for the first
    /// time that means `contextMax` stays `0` and `StatusBarView` hides the
    /// meter — the intended degradation, per #110: an absent meter is merely
    /// missing, while a wrong absolute token count presented as the line where
    /// requests fail is a lie.
    ///
    /// **That is not the whole picture, and the gap is known rather than
    /// overlooked.** On any directory that already has a cached pair, the
    /// restore in `init` has populated both values before the first `result`
    /// arrives, so a *persistent* miss leaves the previous model's numbers
    /// standing — and because the miss path also skips the cache write, they
    /// survive relaunches. Worse, the stale pair can be NARROWER than the
    /// truth (a directory last used on Haiku, reopened on 1M Opus), and that
    /// direction is not covered by the tooltip's level gate — see
    /// `StatusBarView.contextTooltip()`.
    ///
    /// Scoping the cache by model would close it, but `init` restores before
    /// any `system` / `init` frame has been seen, so no *resolved* name exists
    /// at that point — the launcher's requested model does exist, and is not
    /// the same thing (it is nil for the default selection, and `opus[1m]`
    /// where the resolved name is `claude-opus-4-8[1m]`). Validating rather than
    /// keying — cache the name alongside the pair and drop the restore once
    /// the first `init` disagrees — would preserve the eager restore and is
    /// the better shape; it is left out of #108 only because it is new
    /// behaviour rather than a fix to the reported bug. Hence a warning here.
    ///
    /// With `init.model` as the key source, none of the nine captures taken
    /// for #108 (2026-08-01, CLI 2.1.217) produced a miss. That is a stated
    /// sample, not a proof: nothing in the repo re-runs it, and exactly the
    /// same was believed of `message_start.model` until the default
    /// configuration was actually tried. Custom `ModelProvider` sessions were
    /// not among the nine and are the likeliest place for the two strings to
    /// disagree, since a third-party gateway canonicalises ids its own way.
    ///
    /// Static so `_SidebarLogicProbe` can test it without spawning a shim.
    static func mainModelUsage(
        modelUsage: [String: Any],
        mainModel: String
    ) -> (contextWindow: Int, maxOutputTokens: Int)? {
        guard !mainModel.isEmpty,
              let info = modelUsage[mainModel] as? [String: Any],
              let contextWindow = info["contextWindow"] as? Int,
              contextWindow > 0
        else { return nil }
        // `?? 0` matches the pre-#108 behaviour. Zero is handled downstream:
        // `StatusBarData.hasTrustedThresholds` refuses to derive levels from
        // it rather than treating it as "this model reserves no output".
        return (contextWindow, info["maxOutputTokens"] as? Int ?? 0)
    }

    /// Per-working-directory cache of the last known context limits, restored
    /// on launch so the meter has something to show before the session's first
    /// `result` arrives.
    ///
    /// The `.v2` infix retires the pre-#108 keys, which were written by the
    /// widest-wins picker and so may hold a subagent's window. Without the
    /// bump every existing install would restore its poisoned number on launch
    /// and keep showing it until the first turn completed.
    ///
    /// The infix only guarantees nothing reads the old pair again; the actual
    /// deletion is the opportunistic sweep in `init`. Neither changes the
    /// key's *scope*.
    ///
    /// These are still keyed by directory rather than by model, so a value
    /// cached by a different model in the same directory is still restored as
    /// if it applied. Unchanged by #108 — see `mainModelUsage` for why a
    /// model-scoped key is not a drop-in replacement.
    static func contextMaxKey(_ directory: URL) -> String {
        "statusBar.contextMax.v2.\(directory.path)"
    }

    /// See `contextMaxKey` — the two are written and read as a pair.
    static func maxOutputTokensKey(_ directory: URL) -> String {
        "statusBar.maxOutputTokens.v2.\(directory.path)"
    }

    /// The id of the last `assistant` event streamed for the turn in progress.
    /// Rides on the `completed` push so the phone can draw the two as one
    /// thing, and is consumed when that push is composed — see
    /// `postTaskCompletedNotification`, which clears it whether or not it had
    /// one, so a text-less turn cannot ship the previous turn's id.
    private var lastAssistantEventId: String?

    /// 結果を待っている画像 Read。`tool_use` で入り、`tool_result` で出る。
    ///
    /// **フレームを跨ぐ状態がここに要るのは、画像が行と別のフレームに来る
    /// から。** `pendingPhoneReply` と `lastAssistantEventId` が同じ形。
    ///
    /// `at` は `tool_use` の時点の時刻。**行の `at` はこれを使う** —— 結果が
    /// 来た時刻や、上限で追い出された時刻では、電話が `at` でソートする
    /// 会話の中でその Read が起きた場所からずれる。
    private var pendingImageReads: [(id: String, file: String, at: Date)] = []

    /// pending の上限。結果が来ない Read（セッションが死んだ、CLI が落ちた）
    /// があるので、無限には持たない。
    static let maxPendingImageReads = 32

    /// 上限を超えたぶんを古い側から落とす。
    ///
    /// **新しい側を落とさない。** 直前に始まった Read こそ画面に出る番なので、
    /// そこを捨てると「最近の絵だけ出ない」という一番気づきにくい形になる。
    ///
    /// **落とした分も返す。** 呼び出し側はそれぞれに画像なしの行を出す —— でな
    /// いと、後から来る `tool_result` がもう相手を見つけられず、その Read が
    /// あったことごと沈黙する。長いセッションでは結果の来ない Read（セッション
    /// が死んだ、CLI が落ちた）が 1 件ずつ積み上がり、結果がまだ来る予定の
    /// 隣人を巻き込んで押し出す経路がある — レビューで指摘された。
    static func prunedImageReads(_ reads: [(id: String, file: String, at: Date)],
                                 cap: Int) -> (kept: [(id: String, file: String, at: Date)],
                                               dropped: [(id: String, file: String, at: Date)]) {
        guard reads.count > cap else { return (reads, []) }
        let overflow = reads.count - cap
        return (Array(reads.suffix(cap)), Array(reads.prefix(overflow)))
    }

    /// 同じ `tool_use` が再配送されても、pending には一度しか乗せない。
    ///
    /// `ImagePreviewScript.noteToolUse` の `if (imageReads.has(block.id)) return;`
    /// と同じガード —— そちらは replay 再配送を明示的に弾いている。ここで
    /// 弾かずに毎回 append すると、同じ id が pending に 2 件並び、
    /// `publishImageResultIfAny` の `removeAll` が両方まとめて `resolved` に
    /// 移して同じ Read を 2 回アップロード・2 行発火する。
    static func appendingImageRead(_ reads: [(id: String, file: String, at: Date)],
                                   id: String, file: String,
                                   at: Date) -> [(id: String, file: String, at: Date)] {
        guard !reads.contains(where: { $0.id == id }) else { return reads }
        return reads + [(id: id, file: file, at: at)]
    }

    /// Turn one io_message into phone-bound events and send them.
    ///
    /// **Called after `consumeKeepAliveTraffic`, which is what keeps Canopy's
    /// own synthetic turns off the phone.** A keep-alive is not something the
    /// user did, and it runs hourly on a machine nobody is at — streaming it
    /// would fill the phone's conversation with turns that never happened.
    ///
    /// A bulk history replay does not reach the extractor: it arrives as ONE
    /// message holding a `response.messages` array (which is why
    /// `strippingReplayArtifacts` exists at all), and `SessionEvent.events`
    /// only reads the top-level `type`. Measured on CLI 2.1.258 with Canopy's
    /// own flags — a `--resume` re-emits no historical `assistant` frames.
    private func publishSessionEvents(_ message: [String: Any]) {
        guard let session = boundSession else { return }
        let pending = pendingPhoneReply
        let events = SessionEvent.events(from: message,
                                         sessionId: session.id.uuidString,
                                         resumeId: session.resumeId,
                                         at: Date(),
                                         nextId: { UUID().uuidString },
                                         stampUser: { text in
                                             guard let pending, text == pending.text else { return nil }
                                             return pending.id
                                         },
                                         onImageRead: { [weak self] toolUseId, fileName, at in
                                             guard let self else { return }
                                             self.pendingImageReads = Self.appendingImageRead(
                                                 self.pendingImageReads, id: toolUseId, file: fileName, at: at)
                                             let (kept, dropped) = Self.prunedImageReads(
                                                 self.pendingImageReads, cap: Self.maxPendingImageReads)
                                             self.pendingImageReads = kept
                                             guard !dropped.isEmpty else { return }
                                             // 上限で押し出された Read も、画像なしの素の行だけは出す
                                             // —— 出さないと、これから来る `tool_result` はもう相手が
                                             // いないので、その Read があったことごと沈黙してしまう。
                                             // ファイル名ではなく件数だけを記録する: ファイル名は会話の
                                             // 内容に近いが、件数はこの経路が発火したこと自体を示す。
                                             logger.notice("roster image pending cap dropped \(dropped.count, privacy: .public) read(s)")
                                             for entry in dropped {
                                                 // `at` は tool_use の時刻 —— いま (Date()) にすると、
                                                 // 電話が `at` でソートする会話の中で、追い出された行が
                                                 // 無関係な直近イベントの隣に今の時刻で出てしまう。
                                                 RosterPublisher.current?.sendEvent(
                                                     SessionEvent(eventId: UUID().uuidString,
                                                                  sessionId: session.id.uuidString,
                                                                  resumeId: session.resumeId,
                                                                  kind: .tool,
                                                                  text: "Read: \(entry.file)",
                                                                  at: entry.at))
                                             }
                                         })
        let frame = SessionEvent.ioFrame(in: message)
        // 画像の結果は `events` が空を返すフレーム（tool_result を含む user
        // フレーム）に来るので、**空の guard より先に見る。**
        if let frame {
            publishImageResultIfAny(frame, session: session)
        }
        // **Logged BEFORE the empty guard, and the placement is the point.**
        // The one failure this feature can have is total silence, and the
        // first version had it — reading the outermost envelope produced zero
        // events for a whole session. After the guard this line could never
        // show that, because `events.count` would be unreachable at 0: it
        // would credit itself with evidence it cannot produce. `debug`
        // because it fires several times per turn and says nothing went
        // wrong; raise it to `notice` while chasing a silence.
        logger.debug("[event] \(events.count, privacy: .public) event(s) from \(frame?["type"] as? String ?? "none", privacy: .public)")
        guard !events.isEmpty else { return }
        // Consumed on match, so the pair cannot stamp a second, unrelated
        // turn that happens to carry the same words later.
        if let pending, events.contains(where: { $0.kind == .user && $0.eventId == pending.id }) {
            pendingPhoneReply = nil
        }
        for event in events {
            if event.kind == .assistant { lastAssistantEventId = event.eventId }
            RosterPublisher.current?.sendEvent(event)
        }
    }

    /// 待っていた画像 Read の結果が来たら、2 枚アップロードして 1 行出す。
    ///
    /// **アップロードの成功を待ってから行を出す。** 行が出た = バイトは在る、
    /// という関係が、壊れたサムネイルの出ない唯一の根拠。失敗したら画像なしの
    /// 素のレンチ行を出す —— 行そのものを落とすと、Read があったことすら
    /// 伝わらない。
    ///
    /// **フレームに載った `resultIds` の全件が対象。** 1 件だけ解決して残りを
    /// pending に残すと、その残りはこのフレーム以外に相手が来ないので沈黙
    /// する —— `ImagePreviewScript.noteToolResult` が結果ごとに独立して処理
    /// しているのと同じ理由。画像が無い（文字列 content の失敗した Read、
    /// あるいは配列だが image ブロックが無い）id も同じ扱いで、素の行を出す。
    private func publishImageResultIfAny(_ frame: [String: Any], session: OpenSession) {
        let result = SessionEvent.imageResults(inFrame: frame)
        guard !result.resultIds.isEmpty else { return }

        let sessionId = session.id.uuidString
        let resumeId = session.resumeId
        var imageByToolUseId: [String: (mediaType: String, data: Data)] = [:]
        for image in result.images {
            imageByToolUseId[image.toolUseId] = (image.mediaType, image.data)
        }

        // 一致した pending は先に全部取り除く —— そうしないと、同じフレームが
        // 再配送されたときに二重発火する（アップロードは非同期なので、行を
        // 出す前にこの除去が終わっている必要がある）。
        var resolved: [(id: String, file: String, at: Date)] = []
        pendingImageReads.removeAll { entry in
            guard result.resultIds.contains(entry.id) else { return false }
            resolved.append(entry)
            return true
        }

        for entry in resolved {
            let eventId = UUID().uuidString
            let file = entry.file
            let text = "Read: \(file)"
            let at = entry.at

            func emit(_ image: SessionEvent.ImageInfo?) {
                RosterPublisher.current?.sendEvent(
                    SessionEvent(eventId: eventId, sessionId: sessionId, resumeId: resumeId,
                                 kind: .tool, text: text, at: at, image: image))
            }

            guard let image = imageByToolUseId[entry.id],
                  image.data.count <= RosterImageUploader.maxFullBytes,
                  let size = RosterImageUploader.pixelSize(of: image.data),
                  let thumb = RosterImageUploader.thumbnail(from: image.data)
            else {
                emit(nil)
                continue
            }
            let info = SessionEvent.ImageInfo(width: size.width, height: size.height,
                                              bytes: image.data.count)
            Task { @MainActor in
                let ok = await RosterImageUploader.upload(
                    sessionId: sessionId, eventId: eventId,
                    full: image.data, thumb: thumb, mediaType: image.mediaType)
                emit(ok ? info : nil)
            }
        }
    }

    /// - Parameter finalText: the `result` frame's own `result` field — the
    ///   model's last message. Passed in rather than accumulated: the frame is
    ///   already in hand at this call site, so there is no stream to buffer and
    ///   no JSONL to re-read, and therefore no race with the CLI's flush.
    private func postTaskCompletedNotification(finalText: String?) {
        let body = sessionTitle.isEmpty ? "Task completed" : "\(sessionTitle) — completed"

        // The phone is pushed unconditionally, while the LOCAL banner keeps its
        // `!NSApp.isActive` gate. They answer different questions: that gate
        // means "Canopy is not frontmost on this Mac", which says nothing about
        // whether a human is at this desk — walking away with Canopy frontmost
        // is exactly the case the phone exists for. The accepted cost is a buzz
        // while you are sitting at the Mac; the phone's own Focus settings are
        // the control for that, and gating on activity here would reproduce the
        // MacroPad unread bug where "app is frontmost" was mistaken for "a human
        // is looking".
        //
        // The LOCAL banner keeps showing the plain summary (`body` above,
        // unchanged) — only the push gains the assistant's actual text, cut to
        // the same length the relay itself enforces so Canopy's own truncation
        // point (with an explicit ellipsis) is what the user sees, not
        // whatever the relay's raw 3000-character cap happens to do to it. A
        // turn that produced no text keeps the old summary rather than
        // sending an empty push.
        // **Cleared as this turn's push is composed, whether or not it is
        // used.** A turn that ends without assistant text — tool_use only, a
        // Stop, an API error — otherwise ships the PREVIOUS turn's id, and
        // the phone drops that push as a duplicate of an event it already
        // drew. The completion most worth seeing is exactly the one that
        // disappears. Found by four reviewers independently.
        let eventIdForThisTurn = lastAssistantEventId
        lastAssistantEventId = nil
        if let session = boundSession {
            let pushBody = finalText?.isEmpty == false
                ? Self.truncatedNotificationBody(finalText!, maxBytes: 2400)
                : body
            RosterNotifier.post(kind: .completed,
                                sessionId: session.id.uuidString,
                                resumeId: session.resumeId,
                                title: "Canopy",
                                body: pushBody,
                                // The banner is cut; the conversation should
                                // not be. See `RosterNotifier.post`.
                                bodyFull: finalText,
                                eventId: eventIdForThisTurn,
                                sessionTitle: pushedSessionTitle)
        }

        if webView == nil, !uiClients.isEmpty {
            // The daemon: the attached Mac decides whether it is frontmost.
            uiClients.forEach { $0.deliverUI(.notify(title: "Canopy", body: body)) }
            return
        }
        // `NSApp` is nil in the daemon (no NSApplication, #279).
        if let app = NSApp, app.isActive { return }
        SessionNotifier.post(title: "Canopy", body: body)
    }

    // MARK: - CLI Subprocess Exit Detection

    /// Called when stderr contains evidence that the CLI subprocess died
    /// while the shim (Node.js) is still running.
    private func handleCLISubprocessExit(_ line: String) {
        guard !isIntentionalStop else { return }
        // Extract exit code from "process exited with code NNN"
        let exitCode: Int32
        if let range = line.range(of: "exited with code "),
           let code = Int32(line[range.upperBound...].prefix(while: \.isNumber)) {
            exitCode = code
        } else {
            exitCode = -1
        }
        logger.error("CLI subprocess died (code \(exitCode)), stopping shim")
        // Before the reset clears the turn, and before `stop()` would call it `stopped`.
        recordTurnInterrupted(.crashed)
        resetActivityState()
        stop()
        // Headless: `stop()` makes `handleProcessExit` return early, so free the row here.
        if delegate == nil, let session = boundSession, session.shim === self, session.webView == nil {
            session.shim = nil
            session.status = .dormant
            return
        }
        // `delegate` is a weak ref to the view Coordinator, which can be
        // deallocated while this shim (owned by `OpenSession`) lives on. A
        // dangling nil here makes the delegate calls below no-ops — the
        // silently blank, stuck pane seen when a remote host was rebooted
        // mid-session (win4090, 2026-09-16). Logged at `.error` so that
        // no-op is legible.
        if delegate == nil {
            logger.error("CLI exit with no delegate — pane cannot be notified (session \(self.activeSessionId ?? "nil", privacy: .public))")
        }
        // Same fork as `handleProcessExit`. This IS the path a remote SSH drop
        // takes: the remote CLI dies with the link, the wrapper's `ssh` exits
        // non-zero, and the Node shim stays up to report it over stderr. Route
        // it to the reconnect overlay (which `doReconnect` now completes by
        // reloading the webview) rather than closing the pane.
        // `activeSessionId ?? (isReconnect ? resumeSessionId : nil)`: a
        // reconnect shim has not yet received the CLI's own session id (it
        // arrives only after the resumed CLI boots), so on a repeat drop — a
        // host still down through its reboot window, or an unresolvable
        // `--resume` — only `resumeSessionId` is set, and routing on
        // `activeSessionId` alone dropped those to the crash branch and closed
        // the pane after one attempt. The `isReconnect` gate keeps a
        // first-time open that dies before connecting (bad host, auth, missing
        // remote claude) on the immediate crash/error path rather than
        // spending ~21s of reconnect backoff on a connection that never was.
        if remoteHost != nil, let sessionId = activeSessionId ?? (isReconnect ? resumeSessionId : nil) {
            logger.error("SSH disconnection detected (CLI exit \(exitCode)), requesting reconnect for session \(sessionId, privacy: .public)")
            delegate?.shimProcessDidDisconnect(self, sessionId: sessionId)
        } else {
            delegate?.shimProcessDidCrash(self, status: exitCode)
        }
    }

    // MARK: - Process Exit

    private func handleProcessExit(status: Int32, pid: pid_t, signaled: Bool = false) {
        // The host that would have decided the look is gone. Waiting attaches
        // are refused, with the reason attached clients are given.
        cancelPanelLookWaiters(reattach: false, endReason: Self.sessionEndedReason(
            fatalError: boundSession?.lastFatalError ?? recordedBrokenPipeReason(), status: status, signaled: signaled))
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil

        if !descendantPids.isEmpty {
            Self.killProcessTree(descendantPids)
            descendantPids = []
        }

        // Before the reset clears the turn it describes. A stop recorded its own.
        if !isIntentionalStop { recordTurnInterrupted(.crashed) }

        // Even for intentional stops the bound session is about to be
        // dropped or replaced — clearing here keeps the sidebar consistent
        // through the crash/disconnect/close paths uniformly.
        resetActivityState()

        guard !isIntentionalStop else { return }

        // A shim started with no pane (`SessionStore.startHeadlessSession`) has
        // no coordinator to hear this: end its mirrors' connections and free the
        // row so the next attach or pane starts a fresh shim.
        if delegate == nil, let session = boundSession, session.shim === self, session.webView == nil {
            logger.error("Headless shim exited (status \(status)); dropping its mirrors")
            disconnectMirrors(reason: Self.sessionEndedReason(
                fatalError: session.lastFatalError ?? recordedBrokenPipeReason(), status: status, signaled: signaled))
            session.lastFatalError = nil
            session.shim = nil
            session.status = .dormant
            return
        }

        // A write that got `EPIPE` and this exit are one event. Taking the
        // recorded reason here — ahead of the delegate call that leads to
        // `Detail` reading `lastFatalError` — catches the case where that write
        // has already run.
        //
        // It NARROWS the window rather than closing it, and the lock is not
        // what would close it: a lock orders concurrent access, it does not
        // make a `writeQueue` block that has not run yet run first. If this
        // read wins, the reason is recorded afterwards with nobody left to
        // read it. Draining `writeQueue` here would close that, and is not
        // done: it blocks the main thread on a write to a pipe already known
        // to be dead, and it does not help the commoner case at all — with no
        // write in flight there is no `EPIPE` to wait for and the generic exit
        // status is all there ever was. That baseline is what this improves
        // on; it is not a guarantee against it.
        if boundSession?.lastFatalError == nil, let reason = recordedBrokenPipeReason() {
            boundSession?.lastFatalError = reason
        }

        if remoteHost != nil, let sessionId = activeSessionId ?? (isReconnect ? resumeSessionId : nil) {
            logger.error("SSH disconnection detected (status \(status)), requesting reconnect for session \(sessionId, privacy: .public)")
            delegate?.shimProcessDidDisconnect(self, sessionId: sessionId)
        } else {
            logger.error("Shim exited unexpectedly (status \(status))")
            delegate?.shimProcessDidCrash(self, status: status)
        }
    }

    private func showErrorInWebView(_ message: String) {
        // Park it on the session as well. Every call site is a `start()`
        // failure, and on the one that matters — a fresh pane — the injection
        // below does not survive: the page load that follows replaces whatever
        // it wrote, and `completionHandler: nil` discards the throw if there
        // was nothing to write into. Then the pane closes.
        //
        // The parked copy is the reliable half. It feeds the launcher banner
        // built for issue #194, whose remaining hops already existed; a launch
        // that never got as far as a shim was the one producer not wired to it.
        // That banner's own limit is inherited rather than fixed — it draws
        // where the launcher draws, so with other panes still open the message
        // waits.
        //
        // Nil `boundSession` — the reconnect path — is a no-op here, which is
        // correct: that path retries rather than reporting.
        boundSession?.lastFatalError = message

        if let webView {
            Self.injectErrorBanner(message, into: webView)
        } else {
            uiClients.forEach { $0.deliverUI(.errorBanner(message)) }
        }
    }

    /// Also run by a Mac pane for a daemon session's `MirrorUIFrame.errorBanner`.
    static func injectErrorBanner(_ message: String, into webView: WKWebView) {
        let js = """
        (function(){
            var el = document.getElementById('claude-error');
            if (!el) { el = document.createElement('pre'); el.id = 'claude-error'; document.body.prepend(el); }
            el.style.cssText = 'display:block;position:fixed;top:0;left:0;right:0;z-index:9999;margin:0;padding:12px 16px;background:#fee2e2;color:#991b1b;font-size:13px;white-space:pre-wrap;font-family:-apple-system,sans-serif;';
            el.textContent = \(JSStringLiteral.make(message));
        })()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - VCS Branch Detection

    /// Detect VCS type and current branch/bookmark for status bar display.
    /// Checks for jj first (`.jj/` directory), falls back to git.
    nonisolated static func detectVCSInfo(at directory: URL) -> (type: StatusBarData.VCSType, branch: String)? {
        let fm = FileManager.default

        // Check for jj repo
        let jjDir = directory.appendingPathComponent(".jj")
        if fm.fileExists(atPath: jjDir.path), let jjPath = findExecutable("jj") {
            let status = runCommand(jjPath, args: ["log", "-r", "@", "--no-graph", "-T",
                "if(empty, \"(empty)\", \"(modified)\")"], at: directory)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            // 1. If @ has its own bookmarks, show them
            if let bookmarks = runCommand(jjPath, args: ["log", "-r", "@", "--no-graph", "-T", "bookmarks"], at: directory) {
                let trimmed = bookmarks.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "*", with: "")
                if !trimmed.isEmpty {
                    let first = trimmed.components(separatedBy: " ").first ?? trimmed
                    return (.jj, "\(first) \(status)".trimmingCharacters(in: .whitespaces))
                }
            }

            // 2. No bookmarks on @ — check parent for context ("working on top of main")
            if let parentBookmarks = runCommand(jjPath, args: ["log", "-r", "@-", "--no-graph", "-T", "bookmarks"], at: directory) {
                let trimmed = parentBookmarks.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "*", with: "")
                if !trimmed.isEmpty {
                    let first = trimmed.components(separatedBy: " ").first ?? trimmed
                    return (.jj, "\(first) \(status)".trimmingCharacters(in: .whitespaces))
                }
            }

            // 3. Fallback: short change ID + status
            if let changeId = runCommand(jjPath, args: ["log", "-r", "@", "--no-graph", "-T", "change_id.shortest(8)"], at: directory) {
                let trimmed = changeId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return (.jj, "\(trimmed) \(status)".trimmingCharacters(in: .whitespaces)) }
            }
            return (.jj, "")
        }

        // Fall back to git. `--abbrev-ref HEAD` answers the literal string
        // "HEAD" on a detached checkout rather than failing, so a bare
        // non-empty check rendered a `🌿 HEAD` pill that names nothing —
        // measured in this repo, which is jj-colocated and therefore detached
        // in git terms. A git worktree of a jj repo reaches this branch for
        // real: the linked worktree has no `.jj/` of its own, so the jj probe
        // above misses and every session in it drew that pill. A detached
        // checkout genuinely has no branch, so report none and let the pill
        // hide rather than showing a word the user cannot act on.
        if let branch = runCommand("/usr/bin/git", args: ["rev-parse", "--abbrev-ref", "HEAD"], at: directory) {
            let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "HEAD" { return (.git, trimmed) }
        }

        return nil
    }

    /// Find an executable by name, checking common locations that GUI apps miss from PATH.
    nonisolated private static func findExecutable(_ name: String) -> String? {
        let searchPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            NSHomeDirectory() + "/.local/bin",
            NSHomeDirectory() + "/.cargo/bin",
            NSHomeDirectory() + "/.local/share/mise/shims",
        ]
        for dir in searchPaths {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    /// Run a command and return stdout as String, or nil on failure.
    nonisolated private static func runCommand(_ executable: String, args: [String], at directory: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.currentDirectoryURL = directory
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            logger.debug("runCommand failed: \(executable) \(args.joined(separator: " ")): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: output, encoding: .utf8)
    }

    // MARK: - Process Tree Cleanup

    /// Recursively collect all descendant PIDs of a given process.
    /// Must be called BEFORE terminating the parent — once the parent exits,
    /// children are reparented to PID 1 and pgrep -P no longer finds them.
    private static func collectDescendants(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        let directChildren = pgrepChildren(of: pid)
        var all = directChildren
        for child in directChildren {
            all.append(contentsOf: collectDescendants(of: child))
        }
        return all
    }

    /// Run `pgrep -P <pid>` and return the list of child PIDs.
    private static func pgrepChildren(of pid: pid_t) -> [pid_t] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            logger.warning("pgrep -P \(pid) failed: \(error.localizedDescription, privacy: .public)")
            return []
        }

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return output.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Send SIGTERM to all PIDs, wait briefly, then SIGKILL any survivors.
    private static func killProcessTree(_ pids: [pid_t]) {
        guard !pids.isEmpty else { return }

        for pid in pids {
            kill(pid, SIGTERM)
            logger.info("SIGTERM → PID \(pid)")
        }

        // Brief grace period for clean shutdown
        usleep(200_000) // 200ms

        for pid in pids {
            // Check if still alive (kill with signal 0 tests existence)
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
                logger.info("SIGKILL → PID \(pid) (survived SIGTERM)")
            }
        }
    }
}
