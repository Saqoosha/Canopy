import Foundation
import Network
import os

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "MirrorRecents")

/// Another Mac's closed sessions and recent folders, as its `MirrorServer`
/// answers a `list_recents` line. What lets this Mac start a session over
/// there without anyone touching that Mac: the row feeds `attach` an `open`
/// request, and the server spawns the shim with no pane (see
/// `SessionStore.startHeadlessSession`).
///
/// Travels over the paired mirror socket rather than the relay's roster: it
/// needs the same password an attach needs, and it names every project folder
/// on the machine, which the roster deliberately never carries.
struct MirrorRecents: Equatable {
    struct Session: Equatable, Hashable, Identifiable {
        let id: String
        let title: String
        let project: String
        let timestamp: Date
        /// Open on that Mac. Only a reply limited to a folder lists these.
        var isOpen = false
    }

    var sessions: [Session]
    /// Absolute paths on the other Mac, most recent first.
    var folders: [String]
    /// The folder `sessions` is limited to, echoed from the request. Nil means every folder.
    var cwd: String? = nil
    /// That Mac's No folder (`NoFolder.directory`), which `folders` never lists. Nil from an older server.
    var noFolder: String? = nil

    static let listType = "list_recents"
    static let replyType = "recents"
    static let maxSessions = 20
    static let maxFolders = 10

    /// The server's reply line; `listed` picks its sessions, the wire only caps the counts.
    /// `cwd` is the folder the request named.
    static func replyPayload(sessions: [SessionEntry], folders: [URL], cwd: String? = nil,
                             openIds: Set<String> = []) -> [String: Any] {
        var reply: [String: Any] = [
            "type": replyType,
            "sessions": sessions.prefix(maxSessions).map {
                var row: [String: Any] = ["id": $0.id, "title": $0.title, "project": $0.projectName,
                                          "timestamp": $0.timestamp.timeIntervalSince1970]
                if openIds.contains($0.id) { row["open"] = true }
                return row
            },
            "folders": folders.prefix(maxFolders).map(\.path),
            "noFolder": NoFolder.directory.path,
        ]
        if let cwd { reply["cwd"] = cwd }
        return reply
    }

    /// What a reply may list. A folder's reply keeps open sessions, because Continue has to reach
    /// the newest one; the every-folder list leaves them to the sidebar.
    static func listed(_ candidates: [SessionEntry], cwd: String?, open: Set<String>, hidden: Set<String>) -> [SessionEntry] {
        candidates.filter { $0.canOpen && (cwd != nil || !open.contains($0.id)) && !hidden.contains($0.id) }
    }

    /// A folder's own sessions plus the Recents rows of its removed worktrees (`rescueCheckout`),
    /// newest first. Those transcripts are filed under the dead worktree's folder, so reading
    /// `cwd`'s folder misses them, and a removed folder cannot be picked (#403).
    static func withRescued(_ folderSessions: [SessionEntry], recents: [SessionEntry], cwd: String) -> [SessionEntry] {
        let target = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let have = Set(folderSessions.map(\.id))
        let rescued = recents.filter {
            $0.rescueCheckout?.standardizedFileURL.path == target && !have.contains($0.id)
        }
        guard !rescued.isEmpty else { return folderSessions }
        return Array((folderSessions + rescued).sorted { $0.timestamp > $1.timestamp }.prefix(maxSessions))
    }

    static func requestPayload(token: String, cwd: String?) -> [String: Any] {
        var request = ["type": listType, "token": token]
        if let cwd { request["cwd"] = cwd }
        return request
    }

    /// The folder a request limits its reply to. Anything no path could be reads as none.
    static func requestedFolder(_ dict: [String: Any]) -> String? {
        guard let cwd = dict["cwd"] as? String, cwd.hasPrefix("/"), cwd.utf8.count <= PATH_MAX else { return nil }
        return cwd
    }

    /// `sessions` when this reply really is limited to `folder`, newest first. Nil for a server that
    /// predates the request's `cwd`: it answers with every folder's sessions, and Continue would
    /// resume the newest of those.
    func sessions(in folder: String) -> [Session]? {
        cwd == folder ? sessions : nil
    }

    /// Nil for anything that is not a `recents` reply. A malformed session
    /// entry is skipped rather than failing the whole list.
    static func parse(_ dict: [String: Any]) -> MirrorRecents? {
        guard dict["type"] as? String == replyType else { return nil }
        let sessions = (dict["sessions"] as? [[String: Any]] ?? []).compactMap { raw -> Session? in
            guard let id = raw["id"] as? String, !id.isEmpty else { return nil }
            return Session(
                id: id,
                title: raw["title"] as? String ?? "Untitled",
                project: raw["project"] as? String ?? "",
                timestamp: Date(timeIntervalSince1970: raw["timestamp"] as? Double ?? 0),
                isOpen: raw["open"] as? Bool ?? false
            )
        }
        let folders = (dict["folders"] as? [String] ?? []).filter { $0.hasPrefix("/") }
        let noFolder = (dict["noFolder"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
        return MirrorRecents(sessions: sessions, folders: folders, cwd: dict["cwd"] as? String, noFolder: noFolder)
    }
}

/// An image in a new session's first prompt, as the wire carries it.
struct WireImage: Equatable {
    let mediaType: String
    let base64: String
}

/// What a new session is started with. Rides `MirrorOpenRequest.new`, so the
/// pane that opens a session carries everything the launcher chose.
struct NewSessionOptions: Equatable {
    var model: String? = nil
    var effort: String? = nil
    var permissionMode: PermissionMode? = nil
    var promptText: String? = nil
    var promptImages: [WireImage] = []
    var settledTitle: String? = nil
    var providerId: String? = nil
    var accountId: String? = nil
    /// `OpenSession.coordinatorMode`. Absent on the wire means false, so an older Mac starts a normal session.
    var coordinator = false

    init(model: String? = nil, effort: String? = nil, permissionMode: PermissionMode? = nil, promptText: String? = nil,
         promptImages: [WireImage] = [], settledTitle: String? = nil, providerId: String? = nil, accountId: String? = nil,
         coordinator: Bool = false) {
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.promptText = promptText
        self.promptImages = promptImages
        self.settledTitle = settledTitle
        self.providerId = providerId
        self.accountId = accountId
        self.coordinator = coordinator
    }

    /// Missing or empty keys read as unset; an unknown permission mode is dropped, not guessed.
    init(wire: [String: Any]?) {
        let wire = wire ?? [:]
        func text(_ key: String) -> String? { (wire[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        self.init(model: text("model"), effort: text("effort"),
                  permissionMode: text("permissionMode").flatMap(PermissionMode.init(rawValue:)),
                  promptText: text("promptText"),
                  promptImages: (wire["promptImages"] as? [[String: Any]] ?? []).compactMap {
                      guard let type = $0["mediaType"] as? String, let data = $0["base64"] as? String else { return nil }
                      return WireImage(mediaType: type, base64: data)
                  },
                  settledTitle: text("settledTitle"), providerId: text("providerId"), accountId: text("accountId"),
                  coordinator: wire["coordinator"] as? Bool ?? false)
    }

    /// Why this Mac refuses to start a session with these options, or nil. The
    /// same rule the control API's `open_session` applies.
    func refusal(allowBypass: Bool) -> String? {
        permissionMode == .bypassPermissions && !allowBypass ? "bypass permissions is off on this Mac" : nil
    }

    var wire: [String: Any] {
        var dict: [String: Any] = [:]
        if let model { dict["model"] = model }
        if let effort { dict["effort"] = effort }
        if let permissionMode { dict["permissionMode"] = permissionMode.rawValue }
        if let promptText { dict["promptText"] = promptText }
        if !promptImages.isEmpty { dict["promptImages"] = promptImages.map { ["mediaType": $0.mediaType, "base64": $0.base64] } }
        if let settledTitle { dict["settledTitle"] = settledTitle }
        if let providerId { dict["providerId"] = providerId }
        if let accountId { dict["accountId"] = accountId }
        if coordinator { dict["coordinator"] = true }
        return dict
    }
}

/// What an `attach` asks the server to start when no shim is running for its
/// session id. Sent until an attach succeeds (`OpenSession.pendingMirrorOpen`).
enum MirrorOpenRequest: Equatable {
    /// Resume a closed session; the server takes its folder from its own Recents.
    case resume
    /// `resume` started with these options instead of the server's defaults.
    /// Same `kind` on the wire, so a server that predates it resumes with its defaults.
    case resumeWith(options: NewSessionOptions)
    /// A new session in `cwd` on the other Mac, under the attach's session id
    /// as a placeholder the CLI's own id later replaces.
    case new(cwd: String, options: NewSessionOptions)

    /// `attach_error` messages for an open the server refused or could not start.
    static let notOpenable = "cannot open"
    static let startFailed = "start failed"
    /// `attach_error` for every client of a session `stop_session` ended; read after
    /// "The session on <Mac> stopped: " (`SessionStore.mirrorEndedMessage`).
    static let stoppedByClient = "Stop Session was used."
    /// Sent before the server starts the session, to a client whose attach set `"pending": true`.
    static let pendingType = "attach_pending"

    var isResume: Bool {
        switch self {
        case .resume, .resumeWith: true
        case .new: false
        }
    }

    var wire: [String: Any] {
        switch self {
        case .resume: ["kind": "resume"]
        case .resumeWith(let options): ["kind": "resume", "options": options.wire]
        case .new(let cwd, let options): ["kind": "new", "cwd": cwd, "options": options.wire]
        }
    }

    init?(wire: [String: Any]?) {
        switch wire?["kind"] as? String {
        case "resume":
            if let options = wire?["options"] as? [String: Any] {
                self = .resumeWith(options: NewSessionOptions(wire: options))
            } else {
                self = .resume
            }
        case "new":
            guard let cwd = wire?["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
            self = .new(cwd: cwd, options: NewSessionOptions(wire: wire?["options"] as? [String: Any]))
        default: return nil
        }
    }
}

/// One `list_recents` round trip: connect, send, read one line, close.
/// Runs its connection on the main queue, so every callback may assume the main actor.
@MainActor
final class MirrorRecentsClient {
    enum Failure: Error, Equatable { case refused(String), unreachable }

    /// Live fetches, so one outlives the call that started it.
    private static var inFlight: [ObjectIdentifier: MirrorRecentsClient] = [:]

    private let connection: NWConnection
    private let buffer = NDJSONLineBuffer(acceptsCompressed: false)
    private let token: String
    private let cwd: String?
    private var completion: ((Result<MirrorRecents, Failure>) -> Void)?

    /// `cwd` limits the reply's sessions to that folder on the other Mac.
    static func fetch(host: String, port: UInt16, token: String, cwd: String? = nil,
                      completion: @escaping (Result<MirrorRecents, Failure>) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(.failure(.unreachable))
            return
        }
        let client = MirrorRecentsClient(host: host, port: nwPort, token: token, cwd: cwd, completion: completion)
        inFlight[ObjectIdentifier(client)] = client
        client.start()
    }

    private init(host: String, port: NWEndpoint.Port, token: String, cwd: String?,
                 completion: @escaping (Result<MirrorRecents, Failure>) -> Void) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.token = token
        self.cwd = cwd
        self.completion = completion
    }

    private func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    let request = MirrorRecents.requestPayload(token: self.token, cwd: self.cwd)
                    var payload = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
                    payload.append(0x0A)
                    self.connection.send(content: payload, completion: .contentProcessed { _ in })
                    self.receive()
                case .failed(let error), .waiting(let error):
                    logger.error("list_recents: \(error.localizedDescription, privacy: .public)")
                    self.finish(.failure(.unreachable))
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { self?.finish(.failure(.unreachable)) }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !data.isEmpty, let frames = self.buffer.append(data),
                   let line = NDJSONLineBuffer.lines(from: frames)?.first {
                    let dict = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
                    if let recents = MirrorRecents.parse(dict) {
                        self.finish(.success(recents))
                    } else {
                        let message = dict["message"] as? String ?? "unexpected reply"
                        logger.error("list_recents refused: \(message, privacy: .public)")
                        self.finish(.failure(.refused(message)))
                    }
                } else if isComplete || error != nil {
                    self.finish(.failure(.unreachable))
                } else {
                    self.receive()
                }
            }
        }
    }

    private func finish(_ result: Result<MirrorRecents, Failure>) {
        guard let completion else { return }
        self.completion = nil
        connection.cancel()
        Self.inFlight[ObjectIdentifier(self)] = nil
        completion(result)
    }
}
