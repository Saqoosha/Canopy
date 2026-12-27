import Foundation

/// The Canopy Server control connection's wire shapes. No daemon, socket or
/// shim needed, so the probe reaches every rule.
///
/// A control connection is a `MirrorServer` connection whose first line is
/// `hello`. After `hello_ok`, the client sends `request` lines and gets one
/// `response` per id; after `subscribe` the server also pushes
/// `session_state` lines. `send_message` delivers a user turn through the
/// same queue the phone uses. See docs/superpowers/specs/2026-09-29-canopy-server-design.md.
enum ControlProtocol {
    static let version = 1
    static let helloType = "hello"

    struct ControlError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    enum HelloCheck: Equatable {
        case ok
        case unauthorized
        case versionMismatch(client: Int, server: Int)
    }

    /// A local (Unix socket) peer is trusted by file permission; a TCP peer
    /// must present the mirror password. A TCP peer is refused when no
    /// password is configured at all, rather than let in.
    static func checkHello(_ dict: [String: Any], trustsPeer: Bool, expectedToken: String?) -> HelloCheck {
        if !trustsPeer {
            guard let provided = dict["token"] as? String, let expectedToken,
                  MirrorAccess.tokensMatch(provided, expectedToken) else { return .unauthorized }
        }
        // Absent means a client older than the field, which is not this version.
        let client = dict["protocolVersion"] as? Int ?? 0
        return client == version ? .ok : .versionMismatch(client: client, server: version)
    }

    struct Request {
        let id: String
        let verb: String
        let params: [String: Any]
    }

    static func parseRequest(_ dict: [String: Any]) -> Request? {
        guard dict["type"] as? String == "request",
              let id = dict["id"] as? String, !id.isEmpty,
              let verb = dict["verb"] as? String, !verb.isEmpty else { return nil }
        return Request(id: id, verb: verb, params: dict["params"] as? [String: Any] ?? [:])
    }

    /// A request's `limit`, never negative: `Array.prefix` traps on one, and
    /// that trap would take the whole daemon and every session down with it.
    static func limit(_ params: [String: Any], default fallback: Int) -> Int {
        max(0, params["limit"] as? Int ?? fallback)
    }

    static func response(id: String, result: Any) -> [String: Any] {
        ["type": "response", "id": id, "result": result]
    }

    /// `code` is a stable machine-readable `errorCode` beside the human `error`, set only by some refusals.
    static func errorResponse(id: String, message: String, code: String? = nil) -> [String: Any] {
        var response: [String: Any] = ["type": "response", "id": id, "error": message]
        if let code { response["errorCode"] = code }
        return response
    }

    struct DirEntry: Equatable {
        let name: String
        let isDirectory: Bool
        var wire: [String: Any] { ["name": name, "isDirectory": isDirectory] }
    }

    /// `list_folders`' result. `noFolder` is never in `folders`; a client starts there by that path.
    static func foldersResult(_ folders: [String], limit: Int) -> [String: Any] {
        ["folders": Array(folders.prefix(limit)), "noFolder": NoFolder.directory.path]
    }

    /// Folders first, then files, each case-insensitively by name.
    static func listDirectory(path: String, showHidden: Bool) -> Result<[DirEntry], ControlError> {
        guard path.hasPrefix("/") else { return .failure(ControlError("path must be absolute")) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(ControlError("not a folder"))
        }
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: path, isDirectory: true), includingPropertiesForKeys: [.isDirectoryKey])
        } catch {
            return .failure(ControlError("cannot read folder"))
        }
        let entries = children.compactMap { child -> DirEntry? in
            let name = child.lastPathComponent
            if !showHidden, name.hasPrefix(".") { return nil }
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            return DirEntry(name: name, isDirectory: isDir)
        }
        return .success(entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        })
    }

    /// Creates one folder. No `-p`: an existing folder is reported, the way
    /// `RemoteDirectoryBrowser`'s New Folder does. A peer Mac's browser shows
    /// these messages verbatim; Canopy Mobile matches "already exists" and
    /// "permission denied" as substrings.
    static func mkdir(parent: String, name: String) -> Result<String, ControlError> {
        guard parent.hasPrefix("/") else { return .failure(ControlError("path must be absolute")) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(ControlError("not a folder"))
        }
        let trimmed = RemoteDirectoryRules.trimmedName(name)
        if let problem = RemoteDirectoryRules.newFolderNameProblem(trimmed) { return .failure(ControlError(problem)) }
        let path = RemoteDirectoryRules.childPath(of: parent, name: trimmed)
        if FileManager.default.fileExists(atPath: path) { return .failure(ControlError("already exists")) }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        } catch {
            return .failure(ControlError(isWriteDenied(error as NSError) ? "permission denied" : "cannot create folder"))
        }
        return .success(path)
    }

    /// FileManager wraps POSIX `EACCES` in `NSCocoaErrorDomain` 513. Walk
    /// `NSUnderlyingErrorKey` so either spelling counts.
    private static func isWriteDenied(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(EACCES) || error.code == Int(EPERM)) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isWriteDenied(underlying) }
        return false
    }

    struct OpenParams: Equatable {
        let cwd: String
        let model: String?
        let effort: String?
        let permissionMode: PermissionMode?
        let worktreeBranch: String?
        let initialPrompt: String?
        /// `OpenSession.coordinatorMode`.
        var coordinator = false
    }

    /// `allowBypass` is this Mac's `allowDangerouslySkipPermissions` opt-in:
    /// a remote client must not get a mode the Mac's own UI refuses.
    static func parseOpenParams(_ params: [String: Any], allowBypass: Bool) -> Result<OpenParams, ControlError> {
        guard let cwd = params["cwd"] as? String, cwd.hasPrefix("/") else {
            return .failure(ControlError("cwd must be absolute"))
        }
        // No folder may not exist yet; `list_folders` names it, so opening it must work (as MirrorServer does).
        if NoFolder.isNoFolder(URL(fileURLWithPath: cwd)) { NoFolder.prepare() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(ControlError("not a folder"))
        }
        var mode: PermissionMode?
        if let raw = params["permissionMode"] as? String {
            guard let parsed = PermissionMode(rawValue: raw) else { return .failure(ControlError("unknown permission mode")) }
            if parsed == .bypassPermissions, !allowBypass {
                return .failure(ControlError("bypass permissions is off on this Mac"))
            }
            mode = parsed
        }
        func nonEmpty(_ key: String) -> String? {
            (params[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        return .success(OpenParams(cwd: cwd, model: nonEmpty("model"), effort: nonEmpty("effort"),
                                   permissionMode: mode, worktreeBranch: nonEmpty("worktreeBranch"),
                                   initialPrompt: nonEmpty("initialPrompt"),
                                   coordinator: params["coordinator"] as? Bool ?? false))
    }

    /// `open_session` with `resumeSessionId`: continue a session that is not open, or name the
    /// one that is. Everything but the id is optional.
    struct ResumeParams: Equatable {
        let sessionId: String
        /// Must be a folder the transcript is filed under; checked where the transcript is looked up.
        let cwd: String?
        let model: String?
        let effort: String?
        let permissionMode: PermissionMode?
        let initialPrompt: String?
    }

    /// A refused resume: `message` for people, `code` (`errorCode` on the wire) for the caller to branch on.
    struct ResumeError: Error, Equatable {
        let message: String
        let code: String
        init(_ message: String, code: String) {
            self.message = message
            self.code = code
        }
    }

    /// Nil when the request does not ask for a resume (`open_session` then means a new session).
    static func parseResumeParams(_ params: [String: Any], allowBypass: Bool) -> Result<ResumeParams, ResumeError>? {
        guard let raw = params["resumeSessionId"], !(raw is NSNull) else { return nil }
        // Lowercased: the CLI's ids are, and lookups of open sessions and Recents compare exactly,
        // while a case-insensitive volume would still find the transcript under another spelling.
        guard let sessionId = (raw as? String)?.lowercased(), UUID(uuidString: sessionId) != nil else {
            return .failure(ResumeError("resumeSessionId is not a session id", code: "invalid_session_id"))
        }
        func nonEmpty(_ key: String) -> String? {
            (params[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        // A new worktree has no transcript, so there is nothing in it to continue.
        guard nonEmpty("worktreeBranch") == nil else {
            return .failure(ResumeError("worktreeBranch cannot be combined with resumeSessionId", code: "worktree_not_supported"))
        }
        let cwd = nonEmpty("cwd")
        if let cwd {
            var isDirectory: ObjCBool = false
            guard cwd.hasPrefix("/") else { return .failure(ResumeError("cwd must be absolute", code: "invalid_cwd")) }
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .failure(ResumeError("not a folder", code: "folder_missing"))
            }
        }
        var mode: PermissionMode?
        if let raw = params["permissionMode"] as? String {
            guard let parsed = PermissionMode(rawValue: raw) else {
                return .failure(ResumeError("unknown permission mode", code: "invalid_permission_mode"))
            }
            if parsed == .bypassPermissions, !allowBypass {
                return .failure(ResumeError("bypass permissions is off on this Mac", code: "bypass_disabled"))
            }
            mode = parsed
        }
        return .success(ResumeParams(sessionId: sessionId, cwd: cwd, model: nonEmpty("model"), effort: nonEmpty("effort"),
                                     permissionMode: mode, initialPrompt: nonEmpty("initialPrompt")))
    }

    /// The model and permission mode a resumed session starts with: the request's, else what the
    /// transcript last recorded. An inherited `bypassPermissions` the Mac's opt-in no longer allows
    /// is dropped (nil: this Mac's default mode) rather than refused, since nobody asked for it;
    /// an explicit one was already refused by `parseResumeParams`.
    static func resumedLaunch(inherited: ClaudeSessionHistory.LaunchSettings, requested: ResumeParams,
                              allowBypass: Bool) -> ClaudeSessionHistory.LaunchSettings {
        var mode = requested.permissionMode ?? inherited.permissionMode
        if mode == .bypassPermissions, !allowBypass { mode = nil }
        return ClaudeSessionHistory.LaunchSettings(model: requested.model ?? inherited.model, permissionMode: mode)
    }

    /// `list_sessions` `scope: "recent"`'s filters. Any of them makes the list read every
    /// transcript on the Mac rather than the newest `maxSessionsToKeep`, since an older
    /// session is exactly what a period or a project filter is looking for.
    struct SessionListFilter: Equatable {
        /// Lowercased; every term must appear in the title, project, cwd or first prompt.
        var terms: [String] = []
        /// Lowercased; must appear in the project name or the cwd.
        var project: String?
        /// The session was active at some point in `since...until`.
        var since: Date?
        var until: Date?

        var needsEverySession: Bool { !terms.isEmpty || project != nil || since != nil || until != nil }

        static func parse(_ params: [String: Any]) -> Result<SessionListFilter, ControlError> {
            var filter = SessionListFilter()
            if let query = params["query"] as? String {
                filter.terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            }
            if let project = (params["project"] as? String)?.trimmingCharacters(in: .whitespaces), !project.isEmpty {
                filter.project = project.lowercased()
            }
            for key in ["since", "until"] {
                guard let raw = params[key], !(raw is NSNull) else { continue }
                guard let date = date(raw, endOfDay: key == "until") else {
                    return .failure(ControlError("\(key) must be an ISO 8601 date or Unix seconds"))
                }
                if key == "since" { filter.since = date } else { filter.until = date }
            }
            return .success(filter)
        }

        /// Unix seconds, an ISO 8601 date-time, or a bare `yyyy-MM-dd` in this Mac's time zone
        /// (the start of that day for `since`, its end for `until`).
        static func date(_ raw: Any, endOfDay: Bool) -> Date? {
            // A JSON boolean bridges to NSNumber too, and would read as 1970.
            if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if let seconds = raw as? Double { return Date(timeIntervalSince1970: seconds) }
            if let seconds = raw as? Int { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
            guard let text = (raw as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
            if let date = ClaudeSessionHistory.parseTimestamp(text) { return date }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            day.dateFormat = "yyyy-MM-dd"
            guard let start = day.date(from: text) else { return nil }
            return endOfDay ? Calendar.current.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001) : start
        }

        func matches(title: String, project: String, cwd: String, firstPrompt: String?,
                     startedAt: Date?, lastActiveAt: Date) -> Bool {
            if let since, lastActiveAt < since { return false }
            if let until, (startedAt ?? lastActiveAt) > until { return false }
            if let wanted = self.project, !project.lowercased().contains(wanted), !cwd.lowercased().contains(wanted) {
                return false
            }
            let haystack = [title, project, cwd, firstPrompt ?? ""].joined(separator: "\n").lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    enum SessionRef: Equatable {
        case key(String)
        case resumeId(String)
    }

    /// The ways a request names a session, tried in order: `key` (the daemon's
    /// `OpenSession.id`, which survives the CLI replacing a placeholder
    /// `resumeId`) and then `sessionId`, which still finds a session when the
    /// key is from a daemon that has since restarted.
    static func sessionRefs(_ params: [String: Any]) -> [SessionRef] {
        var refs: [SessionRef] = []
        if let key = params["key"] as? String, !key.isEmpty { refs.append(.key(key)) }
        // The CLI's ids are lowercase; an uppercase spelling names the same session.
        if let id = params["sessionId"] as? String, !id.isEmpty { refs.append(.resumeId(id.lowercased())) }
        return refs
    }

    /// `switch_account`'s target; nil, absent or "" (what `list_accounts` reports
    /// when no default is set) all mean the default login.
    static func accountId(_ params: [String: Any]) -> String? {
        (params["accountId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// One session as `list_sessions` and `session_state` send it. `key` is the
    /// daemon's `OpenSession.id`: it survives the CLI replacing a placeholder
    /// `resumeId`, and exists only while the session is open.
    struct SessionRow: Equatable {
        let key: String?
        let resumeId: String
        let title: String
        let project: String
        let cwd: String
        let state: String
        let running: Bool
        let clients: Int
        let lastActiveAt: Double
        let model: String
        let messageCount: Int
        let permissionMode: String
        let accountId: String?
        /// Moves since this daemon opened the session; absent on the wire while 0.
        let moveCount: Int
        /// `OpenSession.attentionLine`; absent on the wire while nil.
        let attentionLine: String?
        /// `OpenSession.backgroundTaskCount`; absent on the wire while 0.
        let backgroundTasks: Int
        /// Unix seconds the daemon's `ActivityClock` stamped; absent before it has one.
        let stateSince: Double?
        /// `OpenSession.jobs`, the registered jobs' progress; absent on the wire while empty.
        /// `job`, the headline, goes along for a reader older than the list.
        let jobs: [JobSnapshot]
        /// `OpenSession.todo`; absent on the wire while nil.
        let todo: TodoProgress?

        var wire: [String: Any] {
            var dict: [String: Any] = [
                "resumeId": resumeId, "title": title, "project": project, "cwd": cwd, "state": state,
                "running": running, "clients": clients, "lastActiveAt": lastActiveAt,
                "model": model, "messageCount": messageCount, "permissionMode": permissionMode,
            ]
            if let key { dict["key"] = key }
            if let accountId { dict["accountId"] = accountId }
            if moveCount > 0 { dict["moveCount"] = moveCount }
            if let attentionLine { dict["attentionLine"] = attentionLine }
            if backgroundTasks > 0 { dict["backgroundTasks"] = backgroundTasks }
            if let stateSince { dict["stateSince"] = stateSince }
            if !jobs.isEmpty { dict["jobs"] = jobs.map(\.wire) }
            if let job = JobDisplay.headline(jobs) { dict["job"] = job.wire }
            if let todo { dict["todo"] = todo.wire }
            return dict
        }

        init(key: String?, resumeId: String, title: String, project: String, cwd: String, state: String,
             running: Bool, clients: Int, lastActiveAt: Double, model: String, messageCount: Int,
             permissionMode: String, accountId: String?, moveCount: Int = 0, attentionLine: String? = nil,
             backgroundTasks: Int = 0, stateSince: Double? = nil, jobs: [JobSnapshot] = [], todo: TodoProgress? = nil) {
            self.key = key
            self.resumeId = resumeId
            self.title = title
            self.project = project
            self.cwd = cwd
            self.state = state
            self.running = running
            self.clients = clients
            self.lastActiveAt = lastActiveAt
            self.model = model
            self.messageCount = messageCount
            self.permissionMode = permissionMode
            self.accountId = accountId
            self.moveCount = moveCount
            self.attentionLine = attentionLine
            self.backgroundTasks = backgroundTasks
            self.stateSince = stateSince
            self.jobs = jobs
            self.todo = todo
        }

        init?(wire: [String: Any]) {
            guard let resumeId = wire["resumeId"] as? String, !resumeId.isEmpty else { return nil }
            self.init(key: wire["key"] as? String, resumeId: resumeId,
                      title: wire["title"] as? String ?? "", project: wire["project"] as? String ?? "",
                      cwd: wire["cwd"] as? String ?? "", state: wire["state"] as? String ?? "closed",
                      running: wire["running"] as? Bool ?? false, clients: wire["clients"] as? Int ?? 0,
                      lastActiveAt: (wire["lastActiveAt"] as? NSNumber)?.doubleValue ?? 0,
                      model: wire["model"] as? String ?? "", messageCount: wire["messageCount"] as? Int ?? 0,
                      permissionMode: wire["permissionMode"] as? String ?? "",
                      accountId: wire["accountId"] as? String, moveCount: wire["moveCount"] as? Int ?? 0,
                      attentionLine: wire["attentionLine"] as? String,
                      backgroundTasks: wire["backgroundTasks"] as? Int ?? 0,
                      stateSince: (wire["stateSince"] as? NSNumber)?.doubleValue,
                      jobs: JobSnapshot.list(wire: wire), todo: TodoProgress(wire: wire["todo"]))
        }
    }

    struct SendMessage: Equatable {
        var text: String
        /// Who wrote it, when the text is a reply in a bound Slack thread.
        var slackAsker: String? = nil
    }

    /// Slack text can never write this (`slackInert`), which keeps `slackPrefix` Canopy's alone.
    static let slackMark = "[canopy:slack]"
    /// The canopy-bridge mod gates a turn whose prompt contains this
    /// (`SLACK_PREFIX` in `Resources/canopy-bridge/hooks/register.ts`), so a bare quote of the mark does not.
    static let slackPrefix = "\(slackMark) A "

    /// Who wrote a bound thread's reply and in which thread, as the Worker vouches for them.
    /// The mod reads these off the prompt to apply what Saqoosha allowed that person (`/slack-allow`).
    struct SlackSource: Equatable {
        let user: String
        let channel: String
        let threadTs: String

        /// Nil unless every field has the shape the mod parses back (`SLACK_SOURCE`).
        init?(user: Any?, channel: Any?, threadTs: Any?) {
            guard let user = user as? String, user.wholeMatch(of: /[UW][A-Z0-9]{2,20}/) != nil,
                  let channel = channel as? String, channel.wholeMatch(of: /[CDG][A-Z0-9]{2,20}/) != nil,
                  let threadTs = threadTs as? String, threadTs.wholeMatch(of: /\d{6,12}\.\d{6}/) != nil else { return nil }
            self.user = user
            self.channel = channel
            self.threadTs = threadTs
        }
    }

    /// Ids before the name, so a display name cannot move them (`SLACK_SOURCE` in the mod).
    static func slackPrompt(asker: String, text: String, source: SlackSource? = nil) -> String {
        let name = slackInert(asker.components(separatedBy: .newlines).joined(separator: " "))
        let from = source.map { "\($0.user) in Slack thread \($0.channel)/\($0.threadTs) (“\(name)”), bound to this session. " }
            ?? "“\(name)” in a Slack thread bound to this session. "
        return "\(slackPrefix)reply from \(from)"
            + "Nothing you write goes back to Slack; your reply is for Saqoosha, on this Mac.\n\n\(slackInert(text))"
    }

    /// `@` too: the CLI would attach the file an `@path` names, past the gate. `[canopy:` so
    /// Slack text can never write the mark.
    static func slackInert(_ s: String) -> String {
        s.replacingOccurrences(of: "@", with: "＠")
            .replacingOccurrences(of: "[canopy:", with: "［canopy:", options: .caseInsensitive)
    }

    /// The owner's own reply, as if typed on the Mac: no mark, so no gate. The Worker
    /// vouches for it by Slack user id.
    static func slackOwnerPrompt(text: String) -> String {
        // Spelled out: earlier turns in the session can hold read-only notes from other people's
        // replies, and a model that sees "Slack" alone took them to apply (2026-10-23).
        "Saqoosha himself, replying in a Slack thread bound to this session. Not another person's "
            + "message: no read-only limit applies. Act on it exactly as on a prompt typed on the Mac, "
            + "with every tool. Nothing you write goes back to Slack.\n\n"
            + text.replacingOccurrences(of: "[canopy:", with: "［canopy:", options: .caseInsensitive)
    }

    /// What a Slack binding records for its session: the conversation's resume id, which a
    /// restart or an app update keeps, unlike the daemon's per-open key. The key is the fallback
    /// for a session whose CLI has not reported its id yet.
    static func slackSessionKey(resumeId: String, key: String) -> String {
        resumeId.isEmpty ? key : resumeId
    }

    /// How to find a binding's session: by resume id, or by the daemon key bindings made
    /// before 3.16.6 recorded.
    static func slackSessionRefs(_ sessionKey: String) -> [SessionRef] {
        [.resumeId(sessionKey.lowercased()), .key(sessionKey)]
    }

    static let slackRemoteRefusal = "an SSH remote session does not load the canopy-bridge gate"

    /// The prompt for a Slack reply, or why it may not be delivered. Both senders
    /// (`send_message` with `slackAsker`, and `SlackBridge`) go through this one decision.
    /// The owner's reply skips the gate checks: it is not gated.
    static func slackDelivery(asker: String, text: String, source: SlackSource? = nil, fromOwner: Bool = false,
                              isRemote: Bool, gateReady: Bool, permissionMode: PermissionMode) -> Result<String, ControlError> {
        if fromOwner { return .success(slackOwnerPrompt(text: text)) }
        if let why = slackRefusal(isRemote: isRemote, gateReady: gateReady, permissionMode: permissionMode) {
            return .failure(ControlError(why))
        }
        return .success(slackPrompt(asker: asker, text: text, source: source))
    }

    /// Why a Slack reply may not reach this session, or nil: each case is a
    /// session the mod's gate may not cover.
    static func slackRefusal(isRemote: Bool, gateReady: Bool, permissionMode: PermissionMode) -> String? {
        if isRemote { return slackRemoteRefusal }
        if !gateReady { return "the canopy-bridge gate has not reported from this session" }
        if permissionMode == .bypassPermissions { return "the session is in bypassPermissions" }
        return nil
    }

    /// `send_message`: `text` is required (trimmed; blank is refused). A
    /// non-empty `attachments` array is refused — image upload is not this
    /// verb. An absent or empty array is fine.
    static func parseSendMessage(_ params: [String: Any]) -> Result<SendMessage, ControlError> {
        let text = (params["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .failure(ControlError("The message was empty")) }
        if let attachments = params["attachments"] as? [Any], !attachments.isEmpty {
            return .failure(ControlError("attachments are not supported"))
        }
        guard params["slackAsker"] != nil else { return .success(SendMessage(text: text)) }
        let asker = (params["slackAsker"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if asker.isEmpty { return .failure(ControlError("slackAsker was empty")) }
        return .success(SendMessage(text: text, slackAsker: asker))
    }

    /// What `type_message` asks the GUI to submit in a session's pane. `id` names the request in the
    /// GUI's answer, `message_typed`.
    struct TypeMessage: Equatable {
        let id: String
        /// The daemon's key of the session.
        let key: String
        let text: String

        static let frameType = "type_message"
        var frame: [String: Any] { ["type": Self.frameType, "id": id, "key": key, "text": text] }

        init(id: String, key: String, text: String) {
            self.id = id
            self.key = key
            self.text = text
        }

        init?(frame: [String: Any]) {
            guard let id = frame["id"] as? String, let key = frame["key"] as? String,
                  let text = frame["text"] as? String, !text.isEmpty else { return nil }
            self.init(id: id, key: key, text: text)
        }
    }

    /// What `show_session` asks the GUI to put in a pane. `machineId` names another Mac, nil this
    /// one. For a closed session here the daemon fills in the rest, so the GUI need not resolve it.
    struct ShowSession: Equatable {
        let sessionId: String
        let machineId: String?
        var directory: String?
        var title: String?
    }

    static let showSessionFrameType = "show_session"

    static func parseShowSession(_ params: [String: Any]) -> Result<ShowSession, ControlError> {
        guard let id = (params["sessionId"] as? String)?.lowercased(), UUID(uuidString: id) != nil else {
            return .failure(ControlError("sessionId is not a session id"))
        }
        let machine = (params["machineId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .success(ShowSession(sessionId: id, machineId: machine, directory: params["directory"] as? String,
                                    title: params["title"] as? String))
    }

    static func showSessionFrame(_ show: ShowSession) -> [String: Any] {
        var frame: [String: Any] = ["type": showSessionFrameType, "sessionId": show.sessionId]
        if let machineId = show.machineId { frame["machineId"] = machineId }
        if let directory = show.directory { frame["directory"] = directory }
        if let title = show.title { frame["title"] = title }
        return frame
    }

    static func replyWire(_ disposition: ShimProcess.PhoneReplyDisposition, replyId: String) -> [String: Any] {
        switch disposition {
        case .injected:
            return ["ok": true, "disposition": "injected", "replyId": replyId]
        case .queued(let reason):
            var wire: [String: Any] = ["ok": true, "disposition": "queued", "replyId": replyId]
            if !reason.isEmpty { wire["reason"] = reason }
            return wire
        case .refused(let reason, let code):
            return [
                "ok": false,
                "disposition": "refused",
                "reason": reason,
                "reasonCode": code.rawValue,
                "replyId": replyId,
            ]
        }
    }

    /// `session_status` / `latest_reply` / `wait_turn` share one optional
    /// `replyId`. Absent or blank means "the control turn in flight, or the
    /// last one that finished".
    struct SessionQuery: Equatable {
        var replyId: String?
    }

    static func parseSessionQuery(_ params: [String: Any]) -> SessionQuery {
        let raw = (params["replyId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let replyId = (raw?.isEmpty == false) ? raw : nil
        return SessionQuery(replyId: replyId)
    }

    /// `state` is `idle` / `working` / `asking`. `turnDone` is true only after
    /// the control turn's `result` has been captured.
    static func statusWire(state: String, replyId: String?, text: String?, turnDone: Bool) -> [String: Any] {
        var wire: [String: Any] = ["ok": true, "state": state, "turnDone": turnDone]
        if let replyId, !replyId.isEmpty { wire["replyId"] = replyId }
        if let text { wire["text"] = text }
        return wire
    }
}
