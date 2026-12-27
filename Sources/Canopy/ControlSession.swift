import Foundation
import os

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "ControlSession")

/// One client's control connection to the daemon, after `hello`.
/// Requests are answered one `response` per id; `subscribe` adds
/// `session_state` pushes when a row changes.
@MainActor
final class ControlSession {
    private let store: SessionStore
    private let send: ([String: Any]) -> Void
    private let allowBypass: () -> Bool
    /// On this Mac's local socket (the GUI), not a TCP client with the mirror password.
    private let isLocal: Bool
    private var subscribed = false
    private var lastPushed: PushState?
    private var lastUpgradeState: UpgradeState?
    private var recheck: Timer?
    private var stopped = false
    /// Open `listen` requests on this connection, by request id.
    private var listens: [String: (waiter: UUID, cursor: ControlEventCursor, timeout: DispatchWorkItem)] = [:]
    /// Runs while `listens` is not empty, so a client parked on a listen can
    /// tell a quiet daemon from a dead connection.
    private var heartbeat: Timer?

    /// Well inside the 90 s read timeout `canopyctl listen --follow` uses.
    static let heartbeatInterval: TimeInterval = 30

    /// `ShimProcess` is not `@Observable`, so a client attaching or a shim
    /// dying changes a row without waking the observation tracker. This
    /// re-reads the rows on a timer and pushes only when they differ.
    static let recheckInterval: TimeInterval = 5

    init(store: SessionStore, isLocal: Bool, allowBypass: @escaping () -> Bool,
         send: @escaping ([String: Any]) -> Void) {
        self.store = store
        self.isLocal = isLocal
        self.allowBypass = allowBypass
        self.send = send
    }

    func stop() {
        ControlBroadcast.unregister(self)
        stopped = true
        recheck?.invalidate()
        recheck = nil
        for id in Array(listens.keys) { endListen(id) }
        heartbeat?.invalidate()
        heartbeat = nil
    }

    func handle(_ dict: [String: Any]) {
        guard !stopped else { return }
        guard let request = ControlProtocol.parseRequest(dict) else {
            logger.error("control: unreadable request (type=\(dict["type"] as? String ?? "nil", privacy: .public))")
            return
        }
        switch request.verb {
        case "list_sessions": listSessions(request)
        case "list_folders": listFolders(request)
        case "browse_dir": browse(request)
        case "mkdir": makeFolder(request)
        case "open_session": openSession(request)
        case "stop_session": stopSession(request)
        case "subscribe": subscribe(request)
        case "rename_session": renameSession(request)
        case "restart_session": restartSession(request)
        case "switch_account": switchAccount(request)
        case "list_accounts": listAccounts(request)
        case "get_usage": getUsage(request)
        case "show_session": showSession(request)
        case "move_session": moveSession(request)
        case "job_watch": jobWatch(request)
        case "job_list": jobList(request)
        case "job_clear": jobClear(request)
        case "job_done": jobDone(request)
        case "roster_secret_changed":
            // The GUI wrote a new relay secret to the Keychain; reconnect with it. Only this
            // Mac's GUI writes that Keychain item, so a TCP client has no business asking.
            guard isLocal else { return fail(request, "local clients only") }
            guard let publisher = RosterPublisher.current else { return fail(request, "no roster publisher in the daemon") }
            publisher.secretChanged()
            reply(request, ["ok": true])
        case "restart_now":
            // Interrupts every running turn on this Mac; only this Mac's GUI may ask.
            guard isLocal else { return fail(request, "local clients only") }
            guard let restart = DaemonUpgradeCenter.shared.restartNow else { return fail(request, "not the session service") }
            if let refusal = restart() { return fail(request, refusal) }
            reply(request, ["ok": true])
        case "mirror_status": reply(request, ["status": MirrorServerStatus.shared.state.wire])
        case "send_message": sendMessage(request)
        case "type_message": typeMessage(request)
        case "message_typed":
            guard isLocal else { return fail(request, "local clients only") }
            guard let id = request.params["id"] as? String else { return fail(request, "id is required") }
            TypedMessages.finish(id: id, (request.params["failure"] as? String).map { .failed($0) } ?? .typed)
            reply(request, ["ok": true])
        case "session_status": sessionStatus(request)
        case "latest_reply": latestReply(request)
        case "wait_turn": waitTurn(request)
        case "pending_requests": pendingRequests(request)
        case "listen": listen(request)
        case "history": history(request)
        case "slack_bind", "slack_unbind", "slack_bindings": slackRequest(request)
        case "list_peers": listPeers(request)
        case "remote_peers": remotePeers(request)
        case "peer_deliver": peerDeliver(request)
        default: fail(request, "unknown verb")
        }
    }

    // MARK: - Verbs

    /// Asks this Mac's GUI to put a session in a pane. Only a local client may: it opens a pane
    /// on the screen of whoever sits here.
    private func showSession(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        switch ControlProtocol.parseShowSession(request.params) {
        case .failure(let error):
            fail(request, error.message, code: "invalid_session_id")
        case .success(var show):
            // First: resolving can scan every transcript and move one, for nobody.
            guard ControlBroadcast.hasLocalSubscribers else { return failNoGUI(request) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Resolved here so a skill hears why a session cannot open, instead of a GUI banner.
                if show.machineId == nil, let open = store.openSession(for: [.resumeId(show.sessionId)]) {
                    // Its row may not have reached the GUI yet.
                    show.directory = open.origin.workingDirectory.path
                    show.title = open.title
                } else if show.machineId == nil {
                    if store.recents.isEmpty { await store.refreshRecents(warmSearchIndex: false, newerPass: false) }
                    guard !stopped else { return }
                    var resolved = store.resolveClosedSession(sessionId: show.sessionId, localCwd: nil)
                    if case .failure(.folderMissing) = resolved {
                        // Recents holds the newest few, and an older session in a removed
                        // worktree still reopens in its checkout.
                        let all = await Task.detached { ClaudeSessionHistory.loadAllSessions(keep: .max, scanLimit: .max) }.value
                        resolved = SessionStore.resolveClosedSession(sessionId: show.sessionId, localCwd: nil, recents: all,
                                                                     knownCheckouts: store.rescueCandidates)
                        guard !stopped else { return }
                    }
                    switch resolved {
                    case .failure(let failure):
                        return fail(request, Self.message(for: failure), code: "not_found")
                    case .success(let found):
                        show.directory = found.directory.path
                        show.title = found.title
                            ?? ClaudeSessionHistory.scanForTranscript(sessionId: show.sessionId).map(ClaudeSessionHistory.title(atPath:))
                    }
                }
                guard ControlBroadcast.toLocalSubscribers(ControlProtocol.showSessionFrame(show)) > 0 else {
                    return failNoGUI(request)
                }
                reply(request, ["shown": true])
            }
        }
    }

    private func failNoGUI(_ request: ControlProtocol.Request) {
        fail(request, "No Canopy window is connected on this Mac", code: "no_gui")
    }

    /// A frame no request asked for, from `ControlBroadcast`.
    func push(_ frame: [String: Any]) {
        guard !stopped else { return }
        send(frame)
    }

    /// Submits text in the session's pane, as if typed there. Only a local client may: it types on
    /// the screen of whoever sits here.
    private func typeMessage(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        let text = (request.params["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return fail(request, "The message was empty") }
        guard let session = requestedSession(request) else { return }
        let message = ControlProtocol.TypeMessage(id: UUID().uuidString, key: session.id.uuidString, text: text)
        guard ControlBroadcast.toLocalSubscribers(message.frame) > 0 else { return failNoGUI(request) }
        TypedMessages.wait(id: message.id) { [weak self] outcome in
            guard let self, !self.stopped else { return }
            switch outcome {
            case .typed: self.reply(request, ["ok": true])
            case .failed(let why): self.fail(request, why, code: "not_typed")
            case .unknown: self.fail(request, "the Canopy window did not answer; the text may still be in", code: "no_answer")
            }
        }
    }

    private func sendMessage(_ request: ControlProtocol.Request) {
        switch ControlProtocol.parseSendMessage(request.params) {
        case .failure(let error):
            fail(request, error.message)
        case .success(let message):
            guard let session = requestedSession(request) else { return }
            guard let shim = session.shim else {
                reply(request, ControlProtocol.replyWire(Self.notRunningRefusal, replyId: UUID().uuidString.lowercased()))
                return
            }
            guard let asker = message.slackAsker else {
                reply(request, Self.submitControlMessage(message.text, to: shim))
                return
            }
            switch ControlProtocol.slackDelivery(asker: asker, text: message.text, isRemote: shim.remoteHost != nil,
                                                 gateReady: shim.slackGateReady, permissionMode: shim.permissionMode) {
            case .failure(let why): fail(request, why.message, code: "slack_refused")
            case .success(let prompt): reply(request, Self.submitControlMessage(prompt, to: shim))
            }
        }
    }

    /// `send_message`'s delivery, also used by a resume that names a session already running
    /// and by `SlackBridge`.
    static func submitControlMessage(_ text: String, to shim: ShimProcess) -> [String: Any] {
        let replyId = UUID().uuidString.lowercased()
        // No-op when a client already holds a channel; opens one when the session has none.
        shim.launchHeadlessChannel()
        shim.noteControlReply(replyId)
        let disposition = shim.submitPhoneReply(text: text, replyId: replyId)
        if case .refused = disposition {
            shim.forgetControlReply(replyId)
        }
        return ControlProtocol.replyWire(disposition, replyId: replyId)
    }

    /// Binding a session to a Slack thread lets other people's replies reach it, read-only behind
    /// the gate. A TCP peer may bind too (a mirror pane, the phone); its token already allows
    /// `send_message` with every tool. A binding outlives a password reset until its TTL.
    /// The Worker holds the bindings; `SlackBridge` relays the request.
    private func slackRequest(_ request: ControlProtocol.Request) {
        guard let bridge = SlackBridge.current else {
            return fail(request, "the Slack bridge is off on this Mac (set canopy.slackBridgeEnabled to true in settings.json)")
        }
        let type: String
        var params: [String: Any] = [:]
        switch request.verb {
        case "slack_bind":
            guard let session = requestedSession(request) else { return }
            guard let shim = session.shim else { return fail(request, "not running") }
            // The same refusal every question would get, said once at bind time.
            if let why = ControlProtocol.slackRefusal(isRemote: shim.remoteHost != nil, gateReady: shim.slackGateReady,
                                                      permissionMode: shim.permissionMode) {
                return fail(request, why)
            }
            guard let permalink = request.params["permalink"] as? String, !permalink.isEmpty else {
                return fail(request, "permalink is required")
            }
            type = "bind"
            params = ["permalink": permalink, "sessionKey": ControlProtocol.slackSessionKey(resumeId: session.resumeId, key: session.id.uuidString),
                      "sessionLabel": session.title]
            if let days = request.params["ttlDays"] as? Int { params["ttlDays"] = days }
        case "slack_unbind":
            guard let channel = request.params["channel"] as? String, let threadTs = request.params["threadTs"] as? String else {
                return fail(request, "channel and threadTs are required")
            }
            type = "unbind"
            params = ["channel": channel, "threadTs": threadTs]
        default:
            type = "list"
        }
        Task { [weak self] in
            switch await bridge.request(type, params) {
            case .success(var result):
                result.removeValue(forKey: "type")
                result.removeValue(forKey: "requestId")
                self?.reply(request, result)
            case .failure(let error):
                self?.fail(request, error.message)
            }
        }
    }

    private func sessionStatus(_ request: ControlProtocol.Request) {
        replyTurn(request, includeText: false)
    }

    private func latestReply(_ request: ControlProtocol.Request) {
        replyTurn(request, includeText: true)
    }

    private func replyTurn(_ request: ControlProtocol.Request, includeText: Bool) {
        let query = ControlProtocol.parseSessionQuery(request.params)
        guard let session = requestedSession(request) else { return }
        guard let shim = session.shim else { fail(request, "not running"); return }
        guard let snap = shim.controlTurnSnapshot(replyId: query.replyId) else {
            fail(request, "unknown reply id")
            return
        }
        reply(request, ControlProtocol.statusWire(
            state: snap.state, replyId: snap.replyId,
            text: includeText ? snap.text : nil, turnDone: snap.turnDone))
    }

    /// `wait_turn` must not block `handle()` — the socket read loop is stuck
    /// until it returns. A later `reply` from the main queue is the shape the
    /// connection already uses. The poll is bounded (0.5 s × 120) so a turn
    /// that never finishes still answers.
    private func waitTurn(_ request: ControlProtocol.Request) {
        let query = ControlProtocol.parseSessionQuery(request.params)
        guard let session = requestedSession(request) else { return }
        guard session.shim != nil else { fail(request, "not running"); return }
        pollTurn(request, session: session, replyId: query.replyId, remaining: 120)
    }

    private static var notRunningRefusal: ShimProcess.PhoneReplyDisposition {
        let dead = ShimProcess.phoneReplyBlockingReason(shimIsLive: false, permissionOutstanding: false, awaitingAnswer: false)!
        return .refused(dead.reason, code: dead.code)
    }

    private func pendingRequests(_ request: ControlProtocol.Request) {
        guard let session = requestedSession(request) else { return }
        reply(request, ["requests": session.shim?.pendingRequestsWire() ?? []])
    }

    private func pollTurn(_ request: ControlProtocol.Request, session: OpenSession, replyId: String?, remaining: Int) {
        guard let shim = session.shim else { fail(request, "not running"); return }
        guard let snap = shim.controlTurnSnapshot(replyId: replyId) else {
            fail(request, "unknown reply id")
            return
        }
        let matched = snap.turnDone
        if matched || remaining <= 0 {
            reply(request, ControlProtocol.statusWire(
                state: snap.state, replyId: snap.replyId, text: snap.text, turnDone: snap.turnDone))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                self?.pollTurn(request, session: session, replyId: replyId, remaining: remaining - 1)
            }
        }
    }

    /// Answers with the first matching event after `since`, or waits for one.
    /// Like `wait_turn` it never blocks `handle()`: the request parks a waiter
    /// on the log and is answered from whichever append matches, or by its timeout.
    private func listen(_ request: ControlProtocol.Request) {
        let params: ControlListenParams
        switch ControlListenParams.parse(request.params) {
        case .success(let parsed): params = parsed
        case .failure(let error): return fail(request, error.message)
        }
        guard listens[request.id] == nil else { return fail(request, "a listen with this id is already open") }
        guard listens.count < Self.maxOpenListens else { return fail(request, "too many open listens") }
        var filter = params.filter
        // Resolved like every other verb, so a stale or mistyped id fails now instead of timing out.
        // With a cursor the session may have closed since; its events are still in the log.
        let refs = ControlProtocol.sessionRefs(request.params)
        if !refs.isEmpty {
            if let session = store.openSession(for: refs) {
                filter.key = session.id.uuidString
                filter.sessionId = nil
            } else if params.since == nil {
                return fail(request, "no such session")
            }
        }
        let log = ControlEventLog.shared
        // A filter left on a session id names a session that is no longer open: it watches nothing.
        let watches = filter.sessionId == nil
        let id = request.id
        let start: ControlEventCursor
        switch log.scan(since: params.since, filter: filter) {
        case .event(let event, let next):
            if watches, event.kind != .gap { log.watch.touch(key: filter.key, now: Date()) }
            return replyEvent(id, event, cursor: next)
        case .wait(let next): start = next
        }
        let waiter = log.addWaiter { [weak self] in
            guard let self, let cursor = self.listens[id]?.cursor else { return }
            switch log.scan(since: cursor, filter: filter) {
            case .event(let event, let next):
                self.endListen(id)
                self.replyEvent(id, event, cursor: next)
            case .wait(let next):
                self.listens[id]?.cursor = next
            }
        }
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let entry = self.listens[id] else { return }
                self.endListen(id)
                logger.notice("control listen \(id, privacy: .public): timed out at \(entry.cursor.wire, privacy: .public)")
                self.replyListen(id, ["timedOut": true, "cursor": entry.cursor.wire])
            }
        }
        if watches { log.watch.begin(waiter, key: filter.key) }
        listens[id] = (waiter, start, timeout)
        updateHeartbeat()
        DispatchQueue.main.asyncAfter(deadline: .now() + params.timeout, execute: timeout)
    }

    static let maxOpenListens = 16

    /// The last turns of a session read from its transcript, whoever typed them.
    /// The read runs off the main actor: a transcript can be tens of MB.
    private func history(_ request: ControlProtocol.Request) {
        let refs = ControlProtocol.sessionRefs(request.params)
        guard !refs.isEmpty else { return fail(request, "key or sessionId is required") }
        let limit = min(max(ControlProtocol.limit(request.params, default: ControlHistory.defaultLimit), 1),
                        ControlHistory.maxLimit)
        var result: [String: Any] = [:]
        let path: String?
        if let session = store.openSession(for: refs) {
            switch session.origin {
            case .remote, .mirror: return fail(request, "the transcript is on another machine")
            case .local, .teleportedFrom: break
            }
            path = ShimProcess.jsonlPath(sessionId: session.resumeId, workingDirectory: session.origin.workingDirectory)
            result["key"] = session.id.uuidString
            result["sessionId"] = session.resumeId
            result["state"] = session.shim?.controlStateWire ?? "idle"
        } else if let sessionId = (request.params["sessionId"] as? String)?.lowercased(), UUID(uuidString: sessionId) != nil {
            // A closed session is still readable by its id.
            path = ClaudeSessionHistory.scanForTranscript(sessionId: sessionId)
            result["sessionId"] = sessionId
        } else {
            return fail(request, "no such session")
        }
        guard let path else { return fail(request, "no transcript for this session") }
        Task { @MainActor [weak self] in
            let turns = await Task.detached { ControlHistory.read(path: path, limit: limit) }.value
            guard let self else { return }
            guard let turns else { return self.fail(request, "transcript unreadable") }
            result["turns"] = turns.map(\.wire)
            self.reply(request, result)
        }
    }

    private func replyEvent(_ id: String, _ event: ControlEvent, cursor: ControlEventCursor) {
        logger.notice("control listen \(id, privacy: .public): \(event.kind.rawValue, privacy: .public) at \(cursor.wire, privacy: .public)")
        replyListen(id, ["event": event.wire, "cursor": cursor.wire])
    }

    /// Captures only the id, so an answered listen holds nothing of its request.
    private func replyListen(_ id: String, _ result: [String: Any]) {
        guard !stopped else { return }
        send(ControlProtocol.response(id: id, result: result))
    }

    private func endListen(_ id: String) {
        guard let entry = listens.removeValue(forKey: id) else { return }
        ControlEventLog.shared.removeWaiter(entry.waiter)
        ControlEventLog.shared.watch.end(entry.waiter, now: Date())
        entry.timeout.cancel()
        updateHeartbeat()
    }

    private func updateHeartbeat() {
        if listens.isEmpty || stopped {
            heartbeat?.invalidate()
            heartbeat = nil
        } else if heartbeat == nil {
            heartbeat = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.send(["type": "heartbeat", "at": Date().timeIntervalSince1970])
                }
            }
        }
    }

    private func listSessions(_ request: ControlProtocol.Request) {
        let limit = ControlProtocol.limit(request.params, default: 50)
        switch request.params["scope"] as? String ?? "open" {
        case "open":
            reply(request, ["sessions": openRows().prefix(limit).map(\.wire)])
        case "recent":
            let filter: ControlProtocol.SessionListFilter
            switch ControlProtocol.SessionListFilter.parse(request.params) {
            case .success(let parsed): filter = parsed
            case .failure(let error): return fail(request, error.message)
            }
            let includeOpen = request.params["includeOpen"] as? Bool == true
            let recentLimit = min(limit, Self.maxRecentLimit)
            Task { @MainActor in
                let entries: [SessionEntry]
                if filter.needsEverySession {
                    entries = await Self.everySession().value
                } else {
                    // Answer from the list the daemon holds; the rescan an ask starts serves the next one.
                    // Nothing in the daemon reads the search index, and it is every transcript on the Mac.
                    if store.recents.isEmpty {
                        await store.refreshRecents(warmSearchIndex: false, newerPass: false)
                    } else {
                        Task { await store.refreshRecents(warmSearchIndex: false, newerPass: false) }
                    }
                    entries = store.recents
                }
                guard !stopped else { return }
                reply(request, ["sessions": recentRows(entries, filter: filter, includeOpen: includeOpen, limit: recentLimit)])
            }
        default:
            fail(request, "unknown scope")
        }
    }

    /// `scope: "recent"`'s rows, newest activity first. Every row carries `sessionId` (the id
    /// `open_session`'s `resumeSessionId` takes, also sent as `resumeId`), `startedAt` and
    /// `firstPrompt` when its transcript records them. With `includeOpen`, open sessions are
    /// listed too, with their `key` and live state.
    private func recentRows(_ entries: [SessionEntry], filter: ControlProtocol.SessionListFilter,
                            includeOpen: Bool, limit: Int) -> [[String: Any]] {
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func extras(_ dict: inout [String: Any], _ entry: SessionEntry?, id: String) {
            dict["sessionId"] = id
            if let startedAt = entry?.startedAt { dict["startedAt"] = startedAt.timeIntervalSince1970 }
            if let prompt = entry?.firstPrompt { dict["firstPrompt"] = prompt }
        }
        var rows: [(at: Double, wire: [String: Any])] = []
        let open = Set(store.openSessions.map(\.resumeId))
        if includeOpen {
            for row in openRows() {
                let entry = byId[row.resumeId]
                guard filter.matches(title: row.title, project: row.project, cwd: row.cwd, firstPrompt: entry?.firstPrompt,
                                     startedAt: entry?.startedAt, lastActiveAt: Date(timeIntervalSince1970: row.lastActiveAt))
                else { continue }
                var dict = row.wire
                extras(&dict, entry, id: row.resumeId)
                rows.append((row.lastActiveAt, dict))
            }
        }
        for entry in entries where entry.canOpen && !open.contains(entry.id) && !store.hiddenIds.contains(entry.id) {
            guard filter.matches(title: entry.title, project: entry.projectName, cwd: entry.projectDirectory.path,
                                 firstPrompt: entry.firstPrompt, startedAt: entry.startedAt, lastActiveAt: entry.timestamp)
            else { continue }
            var dict = ControlProtocol.SessionRow(
                key: nil, resumeId: entry.id, title: entry.title, project: entry.projectName,
                cwd: entry.projectDirectory.path, state: "closed", running: false, clients: 0,
                lastActiveAt: entry.timestamp.timeIntervalSince1970, model: "", messageCount: 0,
                permissionMode: "", accountId: nil).wire
            extras(&dict, entry, id: entry.id)
            rows.append((entry.timestamp.timeIntervalSince1970, dict))
        }
        return rows.sorted { $0.at > $1.at }.prefix(limit).map(\.wire)
    }

    /// Every session on the Mac, uncapped; one read at a time across connections. Headers are
    /// cached by mtime (`ClaudeSessionHistory.cachedMetadata`), so only a first read is slow.
    private static var everySessionRead: Task<[SessionEntry], Never>?

    private static func everySession() -> Task<[SessionEntry], Never> {
        if let running = everySessionRead { return running }
        let task = Task { @MainActor in
            let all = await Task.detached { ClaudeSessionHistory.loadAllSessions(keep: .max, scanLimit: .max) }.value
            everySessionRead = nil
            return all
        }
        everySessionRead = task
        return task
    }

    /// `scope: "recent"`'s ceiling on `limit`: each row can carry 500 characters of prompt.
    static let maxRecentLimit = 500

    private func listFolders(_ request: ControlProtocol.Request) {
        let limit = ControlProtocol.limit(request.params, default: 20)
        let folders = RecentDirectories.load().filter { FileManager.default.fileExists(atPath: $0.path) }
        reply(request, ControlProtocol.foldersResult(folders.map(\.path), limit: limit))
    }

    private func browse(_ request: ControlProtocol.Request) {
        let path = request.params["path"] as? String ?? FileManager.default.homeDirectoryForCurrentUser.path
        switch ControlProtocol.listDirectory(path: path, showHidden: request.params["showHidden"] as? Bool == true) {
        case .success(let entries): reply(request, ["path": path, "entries": entries.map(\.wire)])
        case .failure(let error): fail(request, error.message)
        }
    }

    private func makeFolder(_ request: ControlProtocol.Request) {
        guard let parent = request.params["parent"] as? String, let name = request.params["name"] as? String else {
            fail(request, "parent and name are required")
            return
        }
        switch ControlProtocol.mkdir(parent: parent, name: name) {
        case .success(let path): reply(request, ["path": path])
        case .failure(let error): fail(request, error.message)
        }
    }

    private func openSession(_ request: ControlProtocol.Request) {
        if let resume = ControlProtocol.parseResumeParams(request.params, allowBypass: allowBypass()) {
            switch resume {
            case .success(let params): resumeSession(request, params)
            case .failure(let error): fail(request, error.message, code: error.code)
            }
            return
        }
        let params: ControlProtocol.OpenParams
        switch ControlProtocol.parseOpenParams(request.params, allowBypass: allowBypass()) {
        case .success(let parsed): params = parsed
        case .failure(let error):
            fail(request, error.message)
            return
        }
        let directory = URL(fileURLWithPath: params.cwd, isDirectory: true)
        guard let branch = params.worktreeBranch else {
            return startOpenedSession(request, params, directory: directory)
        }
        // Off main: the checkout and the seed both shell out or walk the repo, and the
        // seed can take seconds on a cold clone. Seeded before the session starts, as
        // the launcher does, so the first turn does not race the copy.
        let seed = CanopySettings.shared.seedWorktreeArtifacts
        // Strong self: once the worktree exists the session starts even if the client left,
        // so it is reachable from the GUI rather than orphaned; `reply` is a no-op when stopped.
        Task { @MainActor in
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try Self.prepareWorktree(repo: directory, branch: branch, seed: seed) }
            }.value
            switch outcome {
            case .success(let (worktree, report)):
                startOpenedSession(request, params, directory: worktree, seedWarning: report?.failureNotice)
            case .failure(let error):
                logger.error("control open_session: worktree failed: \(error.localizedDescription, privacy: .public)")
                fail(request, "worktree failed: \(error.localizedDescription)")
            }
        }
    }

    /// Creates the worktree, then copies the repo's ignored files in when `seed` is on. Blocking.
    nonisolated static func prepareWorktree(repo: URL, branch: String, seed: Bool,
                                            root: URL = GitWorktree.worktreesRoot,
                                            defaults: UserDefaults = .standard) throws -> (URL, GitWorktree.SeedReport?) {
        let worktree = try GitWorktree.createWorktree(repo: repo, branch: branch,
                                                      baseRef: GitWorktree.defaultBaseRef(for: repo),
                                                      root: root, defaults: defaults)
        guard seed else { return (worktree, nil) }
        // From the checkout root: ls-files paths are relative to the dir it runs in, a subfolder `cwd` included.
        return (worktree, GitWorktree.seedIgnoredFiles(repo: GitWorktree.topLevel(of: repo) ?? repo, worktree: worktree))
    }

    private func startOpenedSession(_ request: ControlProtocol.Request, _ params: ControlProtocol.OpenParams,
                                    directory: URL, seedWarning: String? = nil) {
        // A placeholder the CLI's id replaces once a turn has run; follow-ups should use `key`.
        let sessionId = UUID().uuidString.lowercased()
        let options = SessionStore.HeadlessOptions(model: params.model, effort: params.effort,
                                                   permissionMode: params.permissionMode,
                                                   initialPrompt: params.initialPrompt,
                                                   coordinator: params.coordinator)
        guard let shim = store.startHeadlessSession(directory: directory, resumeId: sessionId, isExistingTranscript: false,
                                                    title: nil, options: options),
              let session = shim.boundSession else {
            fail(request, MirrorOpenRequest.startFailed)
            return
        }
        session.openedByControl = true
        // The prompt is stored on the session; nothing sends it until a
        // `launch_claude` assigns a channel. A control open has no webview.
        var result: [String: Any] = ["sessionId": sessionId, "key": session.id.uuidString, "cwd": directory.path]
        if let seedWarning { result["seedWarning"] = seedWarning }
        if session.pendingInitialPrompt != nil {
            let replyId = UUID().uuidString.lowercased()
            session.pendingInitialPromptReplyId = replyId
            result["replyId"] = replyId
            shim.launchHeadlessChannel()
        }
        reply(request, result)
    }

    /// `open_session` with `resumeSessionId`. A session already open is named, never opened twice;
    /// one that is not is resolved the way reopening a closed row in the GUI is
    /// (`SessionStore.resolveClosedSession`) and started headless with `--resume`.
    private func resumeSession(_ request: ControlProtocol.Request, _ params: ControlProtocol.ResumeParams) {
        if let session = store.openSession(for: [.resumeId(params.sessionId)]) {
            if let shim = session.shim, shim.isLive {
                var result = resumeResult(session, alreadyOpen: true)
                if let prompt = params.initialPrompt {
                    result.merge(Self.submitControlMessage(prompt, to: shim)) { _, new in new }
                }
                return reply(request, result)
            }
            // Open but not running (launch-restored, or its shim died): started as itself. A dead
            // shim is parked first, as `restart_session` does; `startHeadlessSession` refuses one.
            if let shim = session.shim {
                // A stop in progress is not a crash to recover from.
                guard !shim.isIntentionalStop else { return fail(request, "the session is stopping", code: "start_failed") }
                store.restartSession(session.id, mirrorsReattach: true)
            }
            guard let shim = store.startHeadlessSession(resumeId: session.resumeId) else {
                return fail(request, MirrorOpenRequest.startFailed, code: "start_failed")
            }
            return finishResume(request, session: session, shim: shim, prompt: params.initialPrompt, alreadyOpen: true)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Resolution reads Recents, which also knows the checkout a removed worktree reopens in.
            if store.recents.isEmpty { await store.refreshRecents(warmSearchIndex: false, newerPass: false) }
            guard !stopped else { return }
            if store.openSession(for: [.resumeId(params.sessionId)]) != nil { return resumeSession(request, params) }
            if let cwd = params.cwd, !ClaudeSessionHistory.isFiled(sessionId: params.sessionId, under: URL(fileURLWithPath: cwd)) {
                return fail(request, "the session's transcript is not filed under cwd", code: "cwd_mismatch")
            }
            let target: (directory: URL, title: String?)
            switch store.resolveClosedSession(sessionId: params.sessionId, localCwd: params.cwd) {
            case .success(let resolved): target = resolved
            case .failure(let failure): return fail(request, Self.message(for: failure), code: failure.code)
            }
            let sessionId = params.sessionId
            // The tail read runs off the main actor, like `history`'s: a transcript can be tens of MB.
            let path = ShimProcess.jsonlPath(sessionId: sessionId, workingDirectory: target.directory)
            let inherited = await Task.detached {
                path.map(ClaudeSessionHistory.lastLaunchSettings(atPath:)) ?? .init()
            }.value
            if path == nil || inherited.model == nil || inherited.permissionMode == nil {
                logger.notice("control open_session: \(sessionId, privacy: .public) inherits model=\(inherited.model ?? "none", privacy: .public) mode=\(inherited.permissionMode?.rawValue ?? "none", privacy: .public) (transcript \(path == nil ? "not found" : "read", privacy: .public))")
            }
            guard !stopped else { return }
            if store.openSession(for: [.resumeId(sessionId)]) != nil { return resumeSession(request, params) }
            let launch = ControlProtocol.resumedLaunch(inherited: inherited, requested: params, allowBypass: allowBypass())
            let options = SessionStore.HeadlessOptions(model: launch.model, effort: params.effort,
                                                       permissionMode: launch.permissionMode)
            guard let shim = store.startHeadlessSession(directory: target.directory, resumeId: sessionId,
                                                        isExistingTranscript: true, title: target.title, options: options),
                  let session = shim.boundSession else {
                return fail(request, MirrorOpenRequest.startFailed, code: "start_failed")
            }
            logger.notice("control open_session: resumed \(sessionId, privacy: .public)")
            finishResume(request, session: session, shim: shim, prompt: params.initialPrompt, alreadyOpen: false)
        }
    }

    /// A resumed session's first turn goes the way `open_session`'s `initialPrompt` does: held on
    /// the session until the headless `launch_claude` assigns a channel.
    private func finishResume(_ request: ControlProtocol.Request, session: OpenSession, shim: ShimProcess,
                              prompt: String?, alreadyOpen: Bool) {
        // Reached only when this request started the shim; a session already running returns earlier.
        session.openedByControl = true
        var result = resumeResult(session, alreadyOpen: alreadyOpen)
        if let prompt, let launchPrompt = LaunchPrompt.make(text: prompt, images: []) {
            let replyId = UUID().uuidString.lowercased()
            session.pendingInitialPrompt = launchPrompt
            session.pendingInitialPromptReplyId = replyId
            result["replyId"] = replyId
            shim.launchHeadlessChannel()
        }
        reply(request, result)
    }

    private func resumeResult(_ session: OpenSession, alreadyOpen: Bool) -> [String: Any] {
        var result: [String: Any] = ["sessionId": session.resumeId, "key": session.id.uuidString,
                                     "cwd": session.origin.workingDirectory.path, "alreadyOpen": alreadyOpen,
                                     "permissionMode": session.permissionMode.rawValue]
        if let model = session.model { result["model"] = model }
        return result
    }

    static func message(for failure: SessionStore.ResumeFailure) -> String {
        switch failure {
        case .invalidSessionId: "resumeSessionId is not a session id"
        case .noTranscript: "no transcript for this session on this Mac"
        case .folderMissing: "the session's folder is gone"
        }
    }

    private func stopSession(_ request: ControlProtocol.Request) {
        // A Stop also ends a reaped session's kept row; that one is no longer open here.
        let refs = ControlProtocol.sessionRefs(request.params)
        if ReapedSessions.shared.remove(refs), store.openSession(for: refs) == nil {
            return reply(request, ["ok": true])
        }
        guard let session = requestedSession(request) else { return }
        // Resumed since its reap and named here by its new key: the old entry goes too.
        ReapedSessions.shared.remove([.resumeId(session.resumeId.lowercased())])
        ControlEventLog.shared.noteClosing(session.id, reason: .stopped)
        store.closeSession(session.id, keepingFailure: false, mirrorEndReason: MirrorOpenRequest.stoppedByClient)
        reply(request, ["ok": true])
    }

    /// Takes no trust argument, so this socket cannot approve a folder (`SessionMove.HostTrustAlert`, `ShimProcess.trustViewers`).
    /// The CLI's own trust file is outside Canopy's reach.
    private func moveSession(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        guard let session = requestedSession(request) else { return }
        guard let path = request.params["path"] as? String, !path.isEmpty else { return fail(request, "path is required") }
        guard let shim = session.shim else { return fail(request, "session is not running") }
        Task { @MainActor [weak self] in
            let refusal = await shim.moveRefusal(to: path)
            guard let self, !stopped else { return }
            if let refusal { return fail(request, refusal) }
            guard session.shim === shim, shim.isLive else { return fail(request, "The session restarted; ask again.") }
            guard shim.requestMove(to: path) else { return fail(request, "A move is already under way.") }
            // The move also waits for these, however long they run; the skill asks whether to stop them.
            reply(request, ["status": "queued", "backgroundTasks": shim.backgroundTaskCount])
        }
    }

    /// Runs a shell command on a timer, so only this Mac's own clients may register one.
    /// Without `probe` the job is uncounted: it shows as running until `job_done`.
    private func jobWatch(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        let p = request.params
        guard let label = (p["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
            return fail(request, "label is required")
        }
        if p["probe"] != nil, !(p["probe"] is String) { return fail(request, "probe must be a string") }
        let probe = (p["probe"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        if p["probe"] != nil, probe == nil { return fail(request, "probe is empty") }
        guard let jobId = jobIdParam(request) else { return }
        let host = (p["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let host, !JobSpec.isValidHost(host) { return fail(request, "host is not a host name") }
        if probe == nil, host != nil || p["total"] != nil || p["stallMinutes"] != nil {
            return fail(request, "host, total and stallMinutes need a probe")
        }
        if p["total"] != nil, (p["total"] as? NSNumber).map({ (1...JobEstimator.maxCount).contains($0.intValue) }) != true {
            return fail(request, "total must be positive")
        }
        let interval = (p["interval"] as? NSNumber)?.doubleValue ?? 150
        guard interval.isFinite else { return fail(request, "interval must be a number of seconds") }
        let stallMinutes = (p["stallMinutes"] as? NSNumber)?.doubleValue
        if let stallMinutes, !(stallMinutes.isFinite && stallMinutes > 0) { return fail(request, "stallMinutes must be positive") }
        if p["wake"] != nil, !(p["wake"] is Bool) { return fail(request, "wake must be true or false") }
        let wake = p["wake"] as? Bool ?? false
        guard let session = requestedSession(request) else { return }
        let spec = JobSpec(resumeId: session.resumeId, label: String(label.prefix(JobSpec.labelLimit)), probe: probe,
                           host: host, total: (p["total"] as? NSNumber)?.intValue,
                           interval: interval, stallMinutes: stallMinutes, wake: wake,
                           jobId: jobId.isEmpty ? nil : jobId)
        guard let snap = JobWatcher.shared.watch(spec) else {
            return fail(request, "this session already has \(JobSpec.perSessionLimit) jobs; clear one first")
        }
        // `wake` is echoed so a client can tell a daemon that does not know the parameter.
        reply(request, ["job": snap.wire, "wake": wake])
    }

    /// `id` from the params: "" (the job without an id) when absent or "", nil after refusing the request.
    private func jobIdParam(_ request: ControlProtocol.Request) -> String? {
        guard let raw = request.params["id"] else { return "" }
        if raw as? String == "" { return "" }
        guard let id = raw as? String, JobSpec.isValidId(id) else {
            fail(request, "id must be 1-\(JobSpec.idLimit) letters, digits, '.', '_' or '-'")
            return nil
        }
        return id
    }

    private func jobList(_ request: ControlProtocol.Request) {
        guard let session = requestedSession(request) else { return }
        let jobs = JobWatcher.shared.snapshots(resumeId: session.resumeId)
        reply(request, ["jobs": jobs.map(\.wire), "job": JobDisplay.headline(jobs)?.wire ?? NSNull()])
    }

    /// Without `id`, clears every job of the session; `id: ""` clears only the job without an id.
    private func jobClear(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        let id: String?
        if request.params["id"] == nil { id = nil } else {
            guard let given = jobIdParam(request) else { return }
            id = given
        }
        guard let session = requestedSession(request) else { return }
        reply(request, ["cleared": JobWatcher.shared.clear(resumeId: session.resumeId, id: id)])
    }

    /// Marks an uncounted job finished.
    private func jobDone(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        guard let id = jobIdParam(request) else { return }
        guard let session = requestedSession(request) else { return }
        guard let snap = JobWatcher.shared.markDone(resumeId: session.resumeId, id: id) else {
            return fail(request, id.isEmpty ? "this session has no job without an id" : "this session has no job '\(id)'")
        }
        guard snap.uncounted else { return fail(request, "a job with a probe finishes when its count does") }
        reply(request, ["job": snap.wire])
    }

    /// The open session a request names, or nil after answering the request with the reason.
    private func requestedSession(_ request: ControlProtocol.Request) -> OpenSession? {
        let refs = ControlProtocol.sessionRefs(request.params)
        guard !refs.isEmpty else {
            fail(request, "key or sessionId is required")
            return nil
        }
        guard let session = store.openSession(for: refs) else {
            fail(request, "no such session")
            return nil
        }
        return session
    }

    private func renameSession(_ request: ControlProtocol.Request) {
        guard let session = requestedSession(request) else { return }
        guard let title = request.params["title"] as? String,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fail(request, "title is required")
            return
        }
        store.commitRename(SessionStore.RenameTarget(sessionId: session.resumeId, openSessionId: session.id,
                                                     currentTitle: session.title), to: title)
        reply(request, ["ok": true])
    }

    /// The daemon has no pane to remount, so after `restartSession` parks the
    /// row it starts the shim again itself.
    private func restartSession(_ request: ControlProtocol.Request) {
        guard let session = requestedSession(request) else { return }
        store.restartSession(session.id, mirrorsReattach: true)
        let started = store.startHeadlessSession(resumeId: session.resumeId) != nil
        // Without this the footer keeps listing the session as on an older extension until the next minute's check.
        DaemonUpgradeCenter.shared.refreshExtensionState?()
        guard started else {
            fail(request, MirrorOpenRequest.startFailed)
            return
        }
        reply(request, ["ok": true])
    }

    private func switchAccount(_ request: ControlProtocol.Request) {
        guard let session = requestedSession(request) else { return }
        let accountId = ControlProtocol.accountId(request.params)
        let account = accountId.flatMap { ClaudeAccountStore.account(id: $0) }
        if accountId != nil, account == nil {
            fail(request, "no such account")
            return
        }
        store.switchAccount(session.id, to: account, mirrorsReattach: true)
        // Same account: nothing was stopped. Another: `restartSession` parked the row.
        let failed = session.shim == nil && store.startHeadlessSession(resumeId: session.resumeId) == nil
        DaemonUpgradeCenter.shared.refreshExtensionState?()
        if failed {
            fail(request, MirrorOpenRequest.startFailed)
            return
        }
        reply(request, ["ok": true])
    }

    /// What the sessions last heard; never a fetch, the endpoint's budget is per account.
    /// With `sessionId`, that session's account is marked `session: true`; no mark means it was not found.
    private func getUsage(_ request: ControlProtocol.Request) {
        let shared = SharedRateLimitData.shared
        let mine = store.openSession(for: ControlProtocol.sessionRefs(request.params))?.shim?.rateLimitAccount
        let accounts = [shared.local] + shared.others.filter { ShimProcess.isWriting(to: $0) || RemoteMirrorBridge.isWriting(to: $0) }
        let now = Date()
        reply(request, ["accounts": accounts.map { account in
            var row = account.usageWire(email: account === shared.local ? ClaudeAccountInfo.current()?.email : nil, now: now)
            if let mine, mine === account { row["session"] = true }
            return row
        }])
    }

    private func listAccounts(_ request: ControlProtocol.Request) {
        let accounts = ClaudeAccountStore.load().map { ["id": $0.id, "name": $0.name] }
        reply(request, ["accounts": accounts, "defaultId": ClaudeAccountStore.defaultAccountId()])
    }

    // MARK: - subscribe

    private func subscribe(_ request: ControlProtocol.Request) {
        reply(request, ["ok": true])
        guard !subscribed else { return }
        subscribed = true
        trackOpenSessions()
        if isLocal {  // only this Mac's GUI shows these
            trackUpgradeState()
            ControlBroadcast.register(self)
        }
        recheck = Timer.scheduledTimer(withTimeInterval: Self.recheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { self.pushIfChanged(self.pushState()) } }
        }
    }

    private struct PushState: Equatable {
        let rows: [ControlProtocol.SessionRow]
        /// Reaped sessions not open again, whose rows a GUI keeps (`ReapedSessions`).
        let reaped: [ControlProtocol.SessionRow]
    }

    private func pushState() -> PushState {
        let rows = openRows()
        let open = Set(rows.map(\.resumeId))
        return PushState(rows: rows, reaped: ReapedSessions.shared.rows.filter { !open.contains($0.resumeId) })
    }

    private func openRows() -> [ControlProtocol.SessionRow] {
        store.openSessions.map { session in
            let activity = SessionActivity.of(session, isUnread: store.unreadSessionIds.contains(session.id))
            return ControlProtocol.SessionRow(
                key: session.id.uuidString, resumeId: session.resumeId, title: session.title,
                project: session.project, cwd: session.origin.workingDirectory.path,
                state: RosterSnapshot.wireState(for: activity), running: session.shim?.isLive == true,
                clients: session.shim?.mirrorCount ?? 0, lastActiveAt: session.lastActiveAt.timeIntervalSince1970,
                model: session.statusBar.model, messageCount: 0,
                permissionMode: session.permissionMode.rawValue, accountId: session.claudeAccount?.id,
                moveCount: session.moveCount, attentionLine: session.attentionLine,
                backgroundTasks: session.backgroundTaskCount,
                stateSince: store.activityStamps[session.id]?.since.timeIntervalSince1970,
                jobs: session.jobs, todo: session.todo)
        }
    }

    /// Re-armed from its own `onChange`, one tracker at a time, like
    /// `AppDelegate.trackMirrorSettings`.
    private func trackOpenSessions() {
        guard !stopped else { return }
        let state = withObservationTracking {
            pushState()
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trackOpenSessions() } }
        }
        pushIfChanged(state)
    }

    /// Re-armed from its own `onChange`, like `trackOpenSessions`.
    private func trackUpgradeState() {
        guard !stopped else { return }
        let state = withObservationTracking {
            DaemonUpgradeCenter.shared.state
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trackUpgradeState() } }
        }
        guard let state, state != lastUpgradeState else { return }
        lastUpgradeState = state
        send(["type": DaemonUpgrade.stateFrameType, "state": state.wire])
    }

    private func pushIfChanged(_ state: PushState) {
        guard !stopped, state != lastPushed else { return }
        lastPushed = state
        send(["type": "session_state", "sessions": state.rows.map(\.wire), "reaped": state.reaped.map(\.wire)])
    }

    // MARK: - Cross-Mac peer messages (PeerRelay)

    /// This Mac's CLI sessions that accept SendMessage, for another Mac's `remote_peers`.
    private func listPeers(_ request: ControlProtocol.Request) {
        Task { @MainActor [weak self] in
            let peers = await Task.detached { PeerRelay.localPeers() }.value
            self?.reply(request, ["machine": PeerRelay.machineName, "peers": peers.map(\.wire)])
        }
    }

    /// Every paired Mac's sessions, each with a local proxy address SendMessage can take.
    /// Only a local client may ask: it opens sockets on this Mac.
    private func remotePeers(_ request: ControlProtocol.Request) {
        guard isLocal else { return fail(request, "local clients only") }
        Task { @MainActor [weak self] in
            let directory = PeerRelay.localDirectory(await Task.detached { PeerRelay.localPeers() }.value)
            var rows: [[String: Any]] = []
            var errors: [[String: Any]] = []
            // Started together, so offline Macs cost one timeout, not one each.
            let pending = CanopySettings.shared.mirrorPeers.keys.sorted().map { machineId in
                Task { @MainActor in
                    PeerAnswer(machineId: machineId,
                               result: await PeerControl.request(machineId: machineId, "list_peers", [:]))
                }
            }
            for task in pending {
                let answer = await task.value
                let machineId = answer.machineId
                switch answer.result {
                case .failure(let failure):
                    errors.append(["machineId": machineId, "error": failure.message(machineName: machineId)])
                case .success(let result):
                    let machine = result["machine"] as? String ?? machineId
                    var unopened = 0
                    for peer in result["peers"] as? [[String: Any]] ?? [] {
                        guard let socket = peer["socket"] as? String else { continue }
                        guard let proxy = PeerRelay.shared.proxy(for: .init(machineId: machineId, socket: socket),
                                                                 in: directory) else {
                            unopened += 1
                            continue
                        }
                        var row = peer
                        row.removeValue(forKey: "socket")
                        row["machine"] = machine
                        row["address"] = "uds:\(proxy)"
                        rows.append(row)
                    }
                    if unopened > 0 {
                        errors.append(["machineId": machineId,
                                       "error": "could not open \(unopened) local proxy socket(s) in \(directory)"])
                    }
                }
            }
            self?.reply(request, ["peers": rows, "errors": errors])
        }
    }

    /// A line another Mac's proxy received, for one of this Mac's sessions.
    private func peerDeliver(_ request: ControlProtocol.Request) {
        guard let to = request.params["to"] as? String, let line = request.params["line"] as? String,
              let fromMachine = request.params["fromMachine"] as? String, !fromMachine.isEmpty else {
            return fail(request, "peer_deliver needs to, line and fromMachine")
        }
        let fromMachineName = request.params["fromMachineName"] as? String
        Task { @MainActor [weak self] in
            if let refusal = await PeerRelay.shared.deliver(to: to, line: line, fromMachine: fromMachine,
                                                            fromMachineName: fromMachineName) {
                self?.fail(request, refusal)
            } else {
                self?.reply(request, ["ok": true])
            }
        }
    }

    // MARK: - Replies

    private func reply(_ request: ControlProtocol.Request, _ result: [String: Any]) {
        guard !stopped else { return }
        send(ControlProtocol.response(id: request.id, result: result))
    }

    private func fail(_ request: ControlProtocol.Request, _ message: String, code: String? = nil) {
        guard !stopped else { return }
        logger.notice("control \(request.verb, privacy: .public) refused: \(message, privacy: .public)")
        send(ControlProtocol.errorResponse(id: request.id, message: message, code: code))
    }
}

/// One Mac's `list_peers` answer; the result dictionary holds only JSON values.
private struct PeerAnswer: @unchecked Sendable {
    let machineId: String
    let result: Result<[String: Any], PeerControl.Failure>
}
