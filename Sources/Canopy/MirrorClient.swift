import AppKit
import Network
import WebKit
import os

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "MirrorAttach")

/// TCP client that bridges a WKWebView's vscodeHost messages to a remote MirrorServer.
@MainActor
final class RemoteMirrorBridge: NSObject, WKScriptMessageHandler {
    enum Outcome: Equatable { case attached, refused(String), dropped }

    var onOutcome: ((Outcome) -> Void)?
    /// The origin's status line, once after `attach_ok` and on every change; never from a Mac older than 2.39.
    var onStatus: (([String: Any]) -> Void)?
    /// A `MirrorFileWire` frame: a file the host is shipping here, or a URL to open.
    var onFileFrame: (([String: Any]) -> Void)?
    /// UI a daemon session asks this pane to show (`MirrorUIFrame`).
    var onUIFrame: ((MirrorUIFrame) -> Void)?
    /// Set: the page is told `openNewInTab`, and its new-tab and `rename_tab`
    /// requests are answered here (`ConversationTabRouting`).
    var onNewConversationTab: ((ConversationTabRouting.NewTab) -> Void)?
    /// The session host's folder, from the page's host state (`ConversationTabRouting.hostCwd`).
    private(set) var hostCwd: String?
    /// Takes the composer text for the page this bridge loads (`data-initial-prompt`).
    var takeComposerPrefill: (() -> String?)?
    /// Set by the daemon's `daemon_restarting`: the next drop may re-attach on its own.
    private(set) var expectsRestart = false
    /// Set by `ShimProcess.sessionRestartingFrameType`: the host restarted this session in place
    /// and it is already running again, so the drop that follows re-attaches at once.
    private(set) var expectsSessionRestart = false
    /// The host said it is starting the session, so a drop after this one is not "could not reach".
    private(set) var sawAttachPending = false
    /// Bumped on every re-arm, so only the latest deadline can fire.
    private var attachDeadlineGeneration = 0
    /// The origin session's account usage (`MirrorUsageFrame`), once it has any and on every
    /// change; never from a Mac that predates the frame.
    var onUsage: (([String: Any]) -> Void)?
    /// The record this bridge's usage lines are filed under, set by the pane from each one; nil
    /// before the first and for this Mac's own account.
    var usageKey: RateLimitAccount.Key?

    /// Every live bridge, for `isWriting(to:)`. Weak, so a closed pane needs no deregistration.
    private static let instances = NSHashTable<RemoteMirrorBridge>.weakObjects()

    /// Whether an attached mirror pane feeds this record — the sidebar's counterpart to
    /// `ShimProcess.isWriting(to:)`, so a remote account's block stays while its pane is attached
    /// and leaves after a drop.
    static func isWriting(to account: RateLimitAccount) -> Bool {
        let registry = SharedRateLimitData.shared
        return instances.allObjects.contains {
            guard let key = $0.usageKey else { return false }
            return registry.canonicalKey(for: key) == account.key
                && $0.attachedDelivered && !$0.terminalDelivered && !$0.closed
        }
    }
    private(set) var extensionVersion: String?
    /// This Mac's daemon: the host's extension folder is ours, kept by cleanup while its shim runs.
    private let hostIsThisMac: Bool
    /// The origin's `OpenSession.id` for this session, from `attach_ok`; nil from a Mac that predates it.
    private(set) var hostSessionId: String?
    /// True for a pane whose webview has a `MirrorAssetSchemeHandler`: the attach then asks for Read images as
    /// `canopy-asset` URLs, so the replay does not carry them as base64.
    private let fetchesImages: Bool
    /// `asset_request`s waiting for their `asset_response`, by request id.
    private var pendingAssets: [String: ([String: Any]) -> Void] = [:]

    /// The live bridge driving `webView`, for a message handler that only has the webview.
    static func bridge(for webView: WKWebView?) -> RemoteMirrorBridge? {
        guard let webView else { return nil }
        return instances.allObjects.first { $0.webView === webView }
    }
    private var attachedDelivered = false
    private var terminalDelivered = false
    private let token: String

    // Touched from the Network queue in `scheduleReceive`; NWConnection is
    // thread-safe and the line buffer is locked internally.
    nonisolated(unsafe) private let connection: NWConnection
    nonisolated(unsafe) private let lineBuffer = NDJSONLineBuffer(acceptsCompressed: true)
    private let queue = DispatchQueue(label: "sh.saqoo.Canopy.MirrorAttach")
    /// Every outbound line, in order; `MirrorOutboundImages` can take a moment on a large image.
    private let sendQueue = DispatchQueue(label: "sh.saqoo.Canopy.MirrorAttach.send")
    private weak var webView: WKWebView?
    private let sessionId: String
    /// The daemon's `OpenSession.id`, when known; outranks `sessionId` at attach.
    private let key: String?
    /// False for the daemon's local socket, which is trusted without a password.
    private let sendsToken: Bool
    private let openRequest: MirrorOpenRequest?
    /// The folder this Mac resolved for a resume; only this Mac's daemon reads it.
    private let resumeCwd: String?
    private var closed = false

    init(endpoint: MirrorEndpoint, sessionId: String, key: String? = nil, token: String, webView: WKWebView,
         fetchesImages: Bool = false, open: MirrorOpenRequest? = nil, resumeCwd: String? = nil) {
        self.fetchesImages = fetchesImages
        self.openRequest = open
        self.resumeCwd = resumeCwd
        self.token = token
        self.sessionId = sessionId
        self.key = key
        self.sendsToken = endpoint.needsToken
        if case .unix = endpoint { hostIsThisMac = true } else { hostIsThisMac = false }
        self.webView = webView
        self.connection = NWConnection(to: endpoint.nwEndpoint, using: endpoint.parameters)
        super.init()
        Self.instances.add(self)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { @MainActor in
                    self?.onReady()
                }
            case .failed(let error):
                logger.error("[mirror-attach] connection failed: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor in
                    guard let self, !self.closed else { return }
                    self.deliverOutcome(.dropped)
                }
            case .waiting(let error):
                logger.error("[mirror-attach] waiting: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor in
                    guard let self, !self.attachedDelivered, !self.closed else { return }
                    self.connection.cancel()
                    self.deliverOutcome(.dropped)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        armAttachDeadline(seconds: 15)
    }

    private func armAttachDeadline(seconds: Int) {
        attachDeadlineGeneration += 1
        let generation = attachDeadlineGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.attachDeadlineGeneration,
                      !self.attachedDelivered, !self.terminalDelivered, !self.closed else { return }
                logger.error("[mirror-attach] no attach_ok within \(seconds) s; giving up")
                self.connection.cancel()
                self.deliverOutcome(.dropped)
            }
        }
    }

    convenience init(host: String, port: UInt16, sessionId: String, token: String, webView: WKWebView,
                     fetchesImages: Bool = false, open: MirrorOpenRequest? = nil) {
        self.init(endpoint: .tcp(host: host, port: port), sessionId: sessionId, token: token, webView: webView,
                  fetchesImages: fetchesImages, open: open)
    }

    func close() {
        guard !closed else { return }
        closed = true
        // Behind any line still on `sendQueue`, so a send queued just before close() is not cut off.
        sendQueue.async { [connection] in connection.cancel() }
        failPendingAssets()
    }

    /// Asks the origin for `path` under its `canopy-asset` root; `completion` gets the `asset_response`, or an
    /// object with only `error` once the connection is gone.
    func requestAsset(path: String, completion: @escaping ([String: Any]) -> Void) {
        guard !closed, !terminalDelivered else {
            completion(["error": "not connected"])
            return
        }
        let id = UUID().uuidString
        pendingAssets[id] = completion
        sendJSONObject(["type": "asset_request", "id": id, "path": path])
    }

    /// The original bytes behind a thumbnail's `canopy-asset://ext/img/<id>` URL, as a data URL for
    /// `ImagePopupWindow`; nil when `url` is not one or the origin cannot serve it.
    func fullImageDataURL(for url: String, completion: @escaping (String?) -> Void) {
        guard let path = Self.fullImagePath(forThumbnailURL: url) else {
            logger.error("[mirror-attach] not a mirror thumbnail URL: \(url.prefix(40), privacy: .public)")
            completion(nil)
            return
        }
        requestAsset(path: path) { reply in
            guard let mime = reply["mime"] as? String, let base64 = reply["base64"] as? String else {
                logger.error("[mirror-attach] full-size image unavailable: \(reply["error"] as? String ?? "no data", privacy: .public)")
                completion(nil)
                return
            }
            completion("data:\(mime);base64,\(base64)")
        }
    }

    /// The `asset_request` path for the original behind a thumbnail's `canopy-asset://ext/img/<id>`.
    nonisolated static func fullImagePath(forThumbnailURL url: String) -> String? {
        let prefix = "\(MirrorConnection.assetScheme)://ext/img/"
        guard url.hasPrefix(prefix), url.count > prefix.count else { return nil }
        return "imgfull/" + url.dropFirst(prefix.count)
    }

    private func failPendingAssets() {
        let pending = pendingAssets
        pendingAssets.removeAll()
        for completion in pending.values { completion(["error": "not connected"]) }
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let dict = message.body as? [String: Any] else { return }
        Self.route(dict, answersTabs: onNewConversationTab != nil,
                   answer: { [weak self] in self?.webView?.deliver($0) },
                   openTab: { [weak self] in self?.onNewConversationTab?($0) },
                   forward: { [weak self] in self?.sendJSONObject($0) })
    }

    /// A page message: answered here (`answer`, plus `openTab` for a fork), or sent to the host (`forward`).
    nonisolated static func route(_ dict: [String: Any], answersTabs: Bool,
                      answer: ([String: Any]) -> Void,
                      openTab: (ConversationTabRouting.NewTab) -> Void,
                      forward: ([String: Any]) -> Void) {
        if answersTabs, let (kind, requestId) = ConversationTabRouting.answeredRequest(dict) {
            answer(ConversationTabRouting.response(kind: kind, requestId: requestId))
            if let tab = ConversationTabRouting.newTab(dict) { openTab(tab) }
            return
        }
        if let requestId = acceptDiffRequestId(dict) {
            answer(acceptDiffNotFound(requestId: requestId))
            return
        }
        forward(dict)
    }

    /// The id of an `accept_diff` request, or nil. Answered here with `found: false`, the page
    /// accepts at once (`acceptFallback` in the 2.1.337 bundle) instead of waiting on the host;
    /// a shim shows no diff editor, so there is no edited proposal to lose.
    nonisolated static func acceptDiffRequestId(_ dict: [String: Any]) -> String? {
        guard dict["type"] as? String == "request",
              (dict["request"] as? [String: Any])?["type"] as? String == "accept_diff" else { return nil }
        return dict["requestId"] as? String
    }

    nonisolated static func acceptDiffNotFound(requestId: String) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "response", "requestId": requestId,
                     "response": ["type": "accept_diff_response", "found": false]] as [String: Any]]
    }

    /// `.attached` is delivered at most once; one terminal outcome (`.refused` or `.dropped`) is delivered at most once, after which nothing more is.
    private func deliverOutcome(_ outcome: Outcome) {
        if terminalDelivered { return }
        switch outcome {
        case .attached:
            guard !attachedDelivered else { return }
            attachedDelivered = true
        case .refused, .dropped:
            terminalDelivered = true
            failPendingAssets()
        }
        logger.notice("[mirror-attach] outcome \(String(describing: outcome), privacy: .public); handler set: \(self.onOutcome != nil)")
        onOutcome?(outcome)
    }

    private func onReady() {
        guard !closed else { return }
        logger.notice("[mirror-attach] connected")
        // Token is caller-supplied: a peer's stored password, or this Mac's own for the DEBUG window.
        // `compress`: the transcript replay arrives as one line, and that line is what a slow
        // uplink spends its time on (see `MirrorWire`).
        // `images` (`fetchesImages`): Read images arrive as `canopy-asset` URLs fetched on scroll, not as base64.
        var attach: [String: Any] = ["type": "attach", "sessionId": sessionId, "token": token, "client": "mac", "status": true,
                                     "compress": MirrorWire.compressionName, "files": true, "usage": true, "images": fetchesImages,
                                     // Only a pane re-attaches after `daemon_restarting`; the DEBUG attach window does not.
                                     "restart": onUIFrame != nil,
                                     // Only a pane that shows them; the DEBUG attach window would leave an alert unanswered.
                                     "ui": onUIFrame != nil]
        if let key { attach["key"] = key }
        if !sendsToken { attach["token"] = nil }
        // `open`: start this session over there if nothing is running it yet (a Recents or folder row).
        if let openRequest {
            attach["open"] = openRequest.wire
            attach["pending"] = true
        }
        if let openRequest, openRequest.isResume, let resumeCwd { attach["cwd"] = resumeCwd }
        sendJSONObject(attach)
        scheduleReceive()
    }

    nonisolated private func scheduleReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                logger.error("[mirror-attach] receive error: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard !self.closed else { return }
                        self.deliverOutcome(.dropped)
                    }
                }
                return
            }
            if let data, !data.isEmpty {
                guard let frames = self.lineBuffer.append(data), let lines = NDJSONLineBuffer.lines(from: frames) else {
                    logger.error("[mirror-attach] unreadable frame (over \(NDJSONLineBuffer.maxLineBytes) bytes, or a bad Z header or payload); closing")
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard !self.closed else { return }
                            self.connection.cancel()
                            self.deliverOutcome(.dropped)
                        }
                    }
                    return
                }
                // In practice the transcript replay; the gap from `attach_ok` is the host's assembly plus transfer.
                for (frame, line) in zip(frames, lines) where line.count >= 1 << 20 {
                    let wire = if case .compressed(let payload, _) = frame { payload.count } else { line.count }
                    logger.notice("[mirror-attach] received a \(line.count, privacy: .public)-byte line (\(wire, privacy: .public) on the wire)")
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { lines.forEach(self.handleLineData) } }
            }
            if isComplete {
                logger.notice("[mirror-attach] the server closed the connection")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard !self.closed else { return }
                        self.deliverOutcome(.dropped)
                    }
                }
                return
            }
            self.scheduleReceive()
        }
    }

    private func handleLineData(_ data: Data) {
        guard !data.isEmpty, !closed else { return }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            logger.error("[mirror-attach] bad JSON: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard let dict = object as? [String: Any] else {
            logger.error("[mirror-attach] JSON root is not an object")
            return
        }
        if dict["type"] as? String == "attach_ok" {
            logger.notice("[mirror-attach] attach_ok")
            extensionVersion = dict["extensionVersion"] as? String
            hostSessionId = (dict["hostSessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // Loaded after attach_ok; for this Mac's daemon, from the folder its shim runs.
            if let webView {
                let local = hostIsThisMac ? extensionVersion.flatMap { $0.isEmpty ? nil : CCExtension.installedPath(version: $0) } : nil
                // Interpolated unescaped into the entry HTML, so only a UUID from the host is accepted.
                let resolvedId = (dict["sessionId"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0 : nil } ?? sessionId
                // `look` is the host's choice (`webview.html`). An older host omits
                // it and the page stays the classic stylesheet.
                let look = WebViewLook(rawValue: dict["look"] as? String ?? "") ?? .classic
                WebViewContainer.loadCCWebview(webView, resumeSessionId: resolvedId,
                                               entryFileName: WebViewContainer.entryFileName(for: nil),
                                               extensionPath: local, initialPrompt: takeComposerPrefill?(),
                                               look: look)
            }
            deliverOutcome(.attached)
            return
        }
        if dict["type"] as? String == MirrorOpenRequest.pendingType {
            // The host is starting the session; that can outlast the connect deadline.
            if !attachedDelivered, !terminalDelivered, !sawAttachPending {
                sawAttachPending = true
                armAttachDeadline(seconds: 120)
            }
            return
        }
        if let type = dict["type"] as? String, type == "attach_error" {
            let message = dict["message"] as? String ?? "attach_error"
            logger.error("[mirror-attach] \(message, privacy: .public)")
            deliverOutcome(.refused(message))
            return
        }
        if dict["type"] as? String == "status" {
            // For the pane's own status bar, not the page.
            onStatus?(dict)
            return
        }
        if dict["type"] as? String == "asset_response" {
            // For the scheme handler or the image window that asked, never the page.
            if let id = dict["id"] as? String, let completion = pendingAssets.removeValue(forKey: id) {
                completion(dict)
            }
            return
        }
        if dict["type"] as? String == "usage" {
            // For the sidebar's usage section, not the page.
            onUsage?(dict)
            return
        }
        if MirrorFileWire.isFileFrame(dict["type"] as? String) {
            // For the pane's receiver, never the page: a chunk is a third of
            // a megabyte of base64 the webview has no use for.
            onFileFrame?(dict)
            return
        }
        if dict["type"] as? String == DaemonUpgrade.restartingFrameType {
            // The drop that follows is a planned restart onto a new build, not a stop.
            expectsRestart = true
            return
        }
        if dict["type"] as? String == ShimProcess.sessionRestartingFrameType {
            expectsSessionRestart = true
            return
        }
        if let frame = MirrorUIFrame(wire: dict) {
            // For the pane (ContentViewer, alert, notification), never posted into the page as is.
            onUIFrame?(frame)
            return
        }
        if dict["type"] as? String == MirrorUIFrame.type {
            logger.error("[mirror-client] unreadable \(MirrorUIFrame.type, privacy: .public) frame dropped")
            return
        }
        guard onNewConversationTab != nil else {
            webView?.deliver(dict)
            return
        }
        if let cwd = ConversationTabRouting.hostCwd(dict) { hostCwd = cwd }
        webView?.deliver(ConversationTabRouting.patchingOpenNewInTab(dict))
    }

    /// Answers an alert the session forwarded.
    func sendUIAnswer(_ answer: MirrorUIAnswer) {
        sendJSONObject(answer.wire)
    }

    private func sendJSONObject(_ payload: [String: Any]) {
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            logger.error("[mirror-attach] send serialize failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let kind = (payload["request"] as? [String: Any])?["type"] as? String ?? payload["type"] as? String ?? "-"
        sendQueue.async { [connection, weak self] in
            // The server drops the whole connection on a line over its limit, so only this message is lost.
            let line: Data
            switch MirrorOutboundImages.outboundLine(data) {
            case .send(let bytes):
                line = bytes
                if bytes.count != data.count + 1 {
                    logger.notice("[mirror-attach] \(kind, privacy: .public) shrunk from \(data.count, privacy: .public) to \(bytes.count - 1, privacy: .public) bytes")
                }
            case .tooBig(let bytes):
                let megabytes = String(format: "%.1f", Double(bytes) / 1_048_576)
                logger.error("[mirror-attach] not sent: \(kind, privacy: .public) is \(bytes, privacy: .public) bytes (\(data.count, privacy: .public) before shrinking), over \(NDJSONLineBuffer.maxLineBytes, privacy: .public)")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.closed else { return }
                        self.onUIFrame?(.errorBanner("Not sent: this message is \(megabytes) MB, more than the \(NDJSONLineBuffer.maxLineBytes >> 20) MB a session connection carries. Attach a smaller file, or pass its path instead."))
                    }
                }
                return
            }
            connection.send(content: line, completion: .contentProcessed { error in
                if let error {
                    logger.error("[mirror-attach] send failed: \(error.localizedDescription, privacy: .public)")
                }
            })
        }
    }
}

/// Serves a mirror pane's `canopy-asset://ext/img/<id>` thumbnails by asking the origin Mac over the bridge,
/// the Mac counterpart of the phone's handler. Only images: the page itself loads from this Mac's extension.
@MainActor
final class MirrorAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    weak var bridge: RemoteMirrorBridge?
    /// Tasks WebKit has not stopped. A stopped task must never be answered, or WebKit raises.
    private var live: [ObjectIdentifier: WKURLSchemeTask] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, url.host == "ext", url.path.hasPrefix("/img/"), let bridge else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        live[key] = urlSchemeTask
        bridge.requestAsset(path: String(url.path.dropFirst())) { [weak self] reply in
            // Capturing the task keeps its address from being reused by a later task while this is pending.
            guard let self, let task = self.live[key], task === urlSchemeTask else { return }
            self.live[key] = nil
            guard let mime = reply["mime"] as? String, let base64 = reply["base64"] as? String,
                  let data = Data(base64Encoded: base64)
            else {
                logger.error("[mirror-attach] image \(url.lastPathComponent, privacy: .public) unavailable: \(reply["error"] as? String ?? "no data", privacy: .public)")
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        live[ObjectIdentifier(urlSchemeTask)] = nil
    }
}
