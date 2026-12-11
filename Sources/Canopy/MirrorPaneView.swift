import SwiftUI
import WebKit
import AppKit
import os

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "MirrorPane")

/// What a dropped mirror connection is. A restart the host already announced
/// wins over "still spawning": `attach_ok` waits for the host's look, so that
/// restart arrives before the pane has ever left `.spawning`. A drop with no
/// such announcement, while still spawning, is a failed open.
enum MirrorPaneDrop: Equatable {
    case sessionRestarted
    case failedOpen
    case disconnected
}

func mirrorPaneDrop(spawning: Bool, expectsSessionRestart: Bool) -> MirrorPaneDrop {
    if expectsSessionRestart { return .sessionRestarted }
    if spawning { return .failedOpen }
    return .disconnected
}

/// A pane showing another Mac's session: the same WKWebView `WebViewContainer`
/// builds, driven over TCP by `RemoteMirrorBridge` instead of by a shim.
/// Reuses `SessionWebViewHost` so a pane swap is the same in-place subview
/// move, and the two-hosts-one-webview re-adoption rule holds here too.
struct MirrorPaneView: NSViewRepresentable {
    let session: OpenSession
    /// Called once with a user-facing message when the attach fails or the session ends; the caller closes the pane.
    let onFailure: (_ message: String, _ ended: Bool) -> Void

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, SessionWebViewHostOwner {
        var consoleHandler: ConsoleLogHandler?
        var linkHandler: LinkClickHandler?
        var inputWidthHandler: InputWidthMessageHandler?
        var lastBoundSessionId: OpenSession.ID?
        var reportedMissingPairing = false
        weak var session: OpenSession?

        /// See `SessionWebViewHost.owner`.
        func reclaim(_ webView: WKWebView) {
            guard webView.uiDelegate !== self || webView.navigationDelegate !== self else { return }
            logger.notice("Host re-pointed mirror webview delegates at its own coordinator (ui was \(SessionWebViewHost.delegateState(webView.uiDelegate, owner: self), privacy: .public), navigation was \(SessionWebViewHost.delegateState(webView.navigationDelegate, owner: self), privacy: .public))")
            webView.navigationDelegate = self
            webView.uiDelegate = self
            // When the other host was dismantled while holding this webview, `dismantleNSView` took
            // the script handlers too. Without `vscodeHost` the page's `init` never reaches the
            // bridge and the pane stays white (seen on a remote Mac after a daemon restart).
            if let session, session.webView === webView, let bridge = RemoteMirrorBridge.bridge(for: webView) {
                registerHandlers(on: webView, bridge: bridge, session: session)
            }
        }

        func registerHandlers(on webView: WKWebView, bridge: RemoteMirrorBridge, session: OpenSession) {
            let ucc = webView.configuration.userContentController
            for name in ["vscodeHost", "consoleLog", "canopyLink", InputWidthProbe.messageHandlerName] {
                ucc.removeScriptMessageHandler(forName: name)
            }
            let consoleHandler = ConsoleLogHandler()
            let linkHandler = LinkClickHandler(workingDirectory: session.origin.workingDirectory, opensLocalFiles: session.isDaemonHosted)
            let inputWidthHandler = InputWidthMessageHandler(statusBarData: session.statusBar)
            ucc.add(consoleHandler, name: "consoleLog")
            ucc.add(linkHandler, name: "canopyLink")
            ucc.add(inputWidthHandler, name: InputWidthProbe.messageHandlerName)
            ucc.add(bridge, name: "vscodeHost")
            self.consoleHandler = consoleHandler
            self.linkHandler = linkHandler
            self.inputWidthHandler = inputWidthHandler
            self.session = session
            webView.navigationDelegate = self
            webView.uiDelegate = self
        }

        /// Retry restarts the session, which rebuilds the webview and re-attaches.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            session?.connection.status = .reconnectFailed
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            logger.error("Navigation failed: \(error.localizedDescription, privacy: .public)")
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url,
               (url.scheme == "http" || url.scheme == "https"),
               navigationAction.navigationType == .linkActivated
            {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            // Safety net: block file:// link navigations that bypass JS interception
            if let url = navigationAction.request.url,
               url.scheme == "file",
               navigationAction.navigationType == .linkActivated
            {
                logger.warning("Blocked file:// navigation: \(url.path, privacy: .public)")
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        // Handle target="_blank" links
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url,
               url.scheme == "http" || url.scheme == "https"
            {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            logger.error("Provisional navigation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SessionWebViewHost {
        let host = SessionWebViewHost()
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.owner = context.coordinator
        context.coordinator.session = session
        SessionWebViewHost.install(webView(coordinator: context.coordinator), in: host)
        context.coordinator.lastBoundSessionId = session.id
        let target = session.webView
        let sessionId = session.id
        DispatchQueue.main.async {
            WebViewContainer.focusIfThisPaneIsFocused(target, sessionId: sessionId)
        }
        return host
    }

    func updateNSView(_ host: SessionWebViewHost, context: Context) {
        guard session.id != context.coordinator.lastBoundSessionId else {
            if let webView = session.webView, let bridge = session.mirrorBridge, webView.superview !== host {
                host.adoptExpectedWebViewIfNeeded()
                registerHandlers(on: webView, bridge: bridge, coordinator: context.coordinator)
            } else {
                host.adoptExpectedWebViewIfNeeded()
            }
            return
        }
        host.subviews.forEach { $0.removeFromSuperview() }
        SessionWebViewHost.install(webView(coordinator: context.coordinator), in: host)
        context.coordinator.lastBoundSessionId = session.id
    }

    static func dismantleNSView(_ host: SessionWebViewHost, coordinator: Coordinator) {
        for sub in host.subviews {
            guard let wk = sub as? WKWebView else {
                sub.removeFromSuperview()
                continue
            }
            // The session still holds this webview (another host takes it over, or the pane only swapped
            // away): stripping it would drop what the page posts meanwhile, a restart's `init` included.
            if coordinator.session?.webView === wk {
                logger.notice("[mirror-pane] dismantle left the live webview's handlers in place")
            } else {
                wk.navigationDelegate = nil
                wk.uiDelegate = nil
                let ucc = wk.configuration.userContentController
                for name in ["vscodeHost", "consoleLog", "canopyLink", InputWidthProbe.messageHandlerName] {
                    ucc.removeScriptMessageHandler(forName: name)
                }
            }
            sub.removeFromSuperview()
        }
    }

    /// Registers this pane's script message handlers on `webView`, replacing
    /// any left from an earlier mount — `dismantleNSView` removes them.
    private func registerHandlers(on webView: WKWebView, bridge: RemoteMirrorBridge, coordinator: Coordinator) {
        coordinator.registerHandlers(on: webView, bridge: bridge, session: session)
    }

    /// Where this pane attaches: another Mac over Tailscale, or this Mac's daemon.
    private func attachTarget() -> (endpoint: MirrorEndpoint, token: String, machine: String)? {
        if let target = session.origin.mirrorTarget {
            guard let token = MirrorAccess.peerToken(machineId: target.machineId) else { return nil }
            return (.tcp(host: target.host, port: target.port), token, session.statusBar.mirrorMachine ?? target.machineId)
        }
        guard session.isDaemonHosted else { return nil }
        return (.unix(path: DaemonPaths.current), "", "this Mac")
    }

    /// The cached webview when the session already has one; otherwise a fresh
    /// webview and bridge, attached in the order the bridge requires:
    /// socket ready → `attach` → page load.
    private func webView(coordinator: Coordinator) -> WKWebView {
        if let cached = session.webView, let bridge = session.mirrorBridge {
            registerHandlers(on: cached, bridge: bridge, coordinator: coordinator)
            return cached
        }
        // Waiting for this Mac's daemon to come up; that wait attaches the bridge.
        if let cached = session.webView, session.isDaemonHosted { return cached }
        guard let target = attachTarget() else {
            logger.error("[mirror-pane] no pairing for \(session.origin.mirrorTarget?.machineId ?? "nil", privacy: .public)")
            if !coordinator.reportedMissingPairing {
                coordinator.reportedMissingPairing = true
                let machine = session.statusBar.mirrorMachine ?? "this Mac"
                DispatchQueue.main.async {
                    onFailure("No password stored for \(machine). Paste its connection in Settings › Remote.", false)
                }
            }
            return WKWebView()
        }
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        config.userContentController = ucc
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        WebViewContainer.addSessionUserScripts(to: ucc)
        // Retained by the configuration for the webview's life.
        let assetHandler = MirrorAssetSchemeHandler()
        config.setURLSchemeHandler(assetHandler, forURLScheme: MirrorConnection.assetScheme)
        let webView = SessionWKWebView(frame: .zero, configuration: config)
        webView.isInspectable = true
        session.webView = webView

        if session.isDaemonHosted, !DaemonPaths.socketIsLive(path: DaemonPaths.current) {
            Task { @MainActor [session, onFailure] in
                let running = await DaemonSupervisor.ensureRunning()
                // The pane may have been closed or remounted during the wait; then this attempt is moot.
                guard session.webView === webView else { return }
                guard running else {
                    onFailure("This Mac's session service did not start. Quit and reopen Canopy to try again.", false)
                    return
                }
                attachBridge(to: webView, target: target, assetHandler: assetHandler, coordinator: coordinator)
            }
            return webView
        }
        attachBridge(to: webView, target: target, assetHandler: assetHandler, coordinator: coordinator)
        return webView
    }

    /// Opens the bridge, then wires its callbacks and the page's handlers to it.
    private func attachBridge(to webView: WKWebView, target: (endpoint: MirrorEndpoint, token: String, machine: String),
                              assetHandler: MirrorAssetSchemeHandler, coordinator: Coordinator) {
        let bridge = RemoteMirrorBridge(endpoint: target.endpoint, sessionId: session.resumeId, key: session.daemonKey,
                                        token: target.token, webView: webView, fetchesImages: true,
                                        open: session.isDaemonHosted ? session.daemonOpenRequest : session.pendingMirrorOpen,
                                        resumeCwd: session.isDaemonHosted ? session.origin.workingDirectory.path : nil)
        assetHandler.bridge = bridge
        registerHandlers(on: webView, bridge: bridge, coordinator: coordinator)
        let machineName = target.machine
        bridge.onStatus = { [weak session] frame in
            guard let session else { return }
            MirrorStatusFrame.apply(frame, to: session.statusBar)
            // Only the daemon's shim writes accountName; this Mac's sync already knows the account.
            if session.isDaemonHosted { session.statusBar.accountName = session.claudeAccount?.name }
        }
        let ownAccountFromThisMac = session.isDaemonHosted
        bridge.onUsage = { [weak bridge] frame in
            guard let bridge else { return }
            // Assigned even when nil, so an origin that moved to this Mac's account drops its block.
            bridge.usageKey = MirrorUsageFrame.key(forFrame: frame, localEmail: ClaudeAccountInfo.current()?.email)
            guard let rateLimits = frame["rate_limits"] as? [String: Any] else { return }
            if let key = bridge.usageKey {
                SharedRateLimitData.shared.account(for: key).updateFromRawUsage(rateLimits)
            } else if ownAccountFromThisMac, MirrorUsageFrame.isUsageFrame(frame) {
                // This Mac's own account, from this Mac's daemon only (another Mac's cache can be older).
                // Applying it also tells the GUI's idle refresh timer the numbers are current.
                SharedRateLimitData.shared.local.updateFromRawUsage(rateLimits)
            }
        }
        bridge.onFileFrame = { [weak session] frame in
            session?.fileTransfer.handle(frame)
        }
        // Taken at load, so an attach that fails first does not lose it.
        bridge.takeComposerPrefill = { [weak session] in
            defer { session?.composerPrefill = nil }
            return session?.composerPrefill
        }
        bridge.terminalContents = { [weak session] in session?.terminal.mentionContents() }
        bridge.deliverPendingStartTask = { [weak session, weak webView] message in
            guard let session else { return }
            guard let task = ConversationTabRouting.takeStartTask(
                pending: &session.pendingStartTask, message: message, canDeliver: webView != nil
            ) else { return }
            webView?.deliver(ConversationTabRouting.startTaskFrame(for: task))
            logger.notice("suggested task: delivered \(task.prompt.count, privacy: .public) chars, mode \(task.permissionMode ?? "-", privacy: .public)")
        }
        // This Mac's daemon, or another Mac's: a fork's transcript is where the session runs,
        // and both can be asked to resume it. SSH-remote panes keep forking in place.
        if session.isDaemonHosted || session.origin.mirrorTarget != nil {
            bridge.onNewConversationTab = { [weak session, weak bridge] tab in
                guard let session else { return }
                SessionStore.shared?.openConversationTab(tab, from: session, hostCwd: bridge?.hostCwd)
            }
        }
        bridge.onUIFrame = { [weak bridge, weak webView] frame in
            switch frame {
            case .showContent(let title, let content, let startLine, let endLine):
                ContentViewer.show(content: content, title: title, in: webView, startLine: startLine, endLine: endLine)
            case .errorBanner(let message):
                if let webView { ShimProcess.injectErrorBanner(message, into: webView) }
            case .alert(let requestId, let message, let detail, let severity, let buttons):
                let alert = NSAlert()
                alert.messageText = message
                alert.informativeText = detail
                alert.alertStyle = severity == "error" ? .critical : severity == "warning" ? .warning : .informational
                buttons.forEach { alert.addButton(withTitle: $0) }
                alert.addButton(withTitle: "Dismiss")
                MirrorUIAlert.open[requestId] = alert
                // From the run loop, not this main-queue block: a modal run inside one stops the main queue,
                // so no frame (a dismiss included) is handled until it closes (measured).
                RunLoop.main.perform(inModes: [.default, .modalPanel]) { MainActor.assumeIsolated {
                    let response = MirrorUIAlert.dismissed.contains(requestId) ? 0 : alert.runModal().rawValue
                    MirrorUIAlert.open[requestId] = nil
                    // Settled elsewhere: there is nothing left to answer.
                    if MirrorUIAlert.dismissed.remove(requestId) != nil { return }
                    let button = MirrorUIAlert.button(response: response, buttons: buttons)
                    guard let bridge else {
                        logger.notice("alert \(requestId, privacy: .public) answered after its pane closed; the session's client left, so it was dismissed there")
                        return
                    }
                    bridge.sendUIAnswer(MirrorUIAnswer(requestId: requestId, button: button))
                } }
            case .dismissAlert(let requestId):
                guard let alert = MirrorUIAlert.open[requestId] else { return }
                MirrorUIAlert.dismissed.insert(requestId)
                // Only the alert on top can be aborted; one under another sends no answer when it closes.
                if NSApp.modalWindow === alert.window { NSApp.abortModal() }
            case .notify(let title, let body):
                guard !NSApp.isActive else { return }
                SessionNotifier.post(title: title, body: body)
            }
        }
        let isDaemon = session.isDaemonHosted
        bridge.onOutcome = { [weak session, weak bridge] outcome in
            guard let session else { return }
            switch outcome {
            case .attached:
                session.status = .live
                session.pendingMirrorOpen = nil
                // The daemon holds the prompt now. A resume's open is resent on every attach,
                // so keeping it here would submit it again after a daemon restart.
                if isDaemon { session.pendingInitialPrompt = nil }
                if let hostId = bridge?.hostSessionId {
                    session.mirrorHostSessionId = hostId
                    if isDaemon { session.daemonKey = hostId }
                }
                if let remote = bridge?.extensionVersion, let local = CCExtension.extensionVersion(), remote != local {
                    logger.notice("[mirror-pane] extension \(local, privacy: .public) here, \(remote, privacy: .public) on \(machineName, privacy: .public)")
                }
            case .refused(let reason):
                let showRefusal: () -> Void
                if case .spawning = session.status, reason != MirrorOpenRequest.stoppedByClient {
                    if isDaemon, reason == MirrorOpenRequest.notOpenable, case .local(let folder) = session.origin {
                        showRefusal = { onFailure(SessionStore.localOpenFailureMessage(folder: folder), false) }
                    } else {
                        showRefusal = { onFailure(SessionStore.mirrorFailureMessage(reason: reason, machineName: machineName), false) }
                    }
                } else {
                    showRefusal = { onFailure(SessionStore.mirrorEndedMessage(reason: reason, machineName: machineName), true) }
                }
                // Our own Stop Session ends this client too, attaching or not; held like a drop, discarded when the stop succeeds.
                if session.isStopping {
                    session.dropHeldByStop = showRefusal
                } else {
                    showRefusal()
                }
            case .dropped:
                session.fileTransfer.connectionDropped()
                let showDrop = { [weak session, weak bridge] in
                    guard let session else { return }
                    let spawning: Bool
                    if case .spawning = session.status { spawning = true } else { spawning = false }
                    switch mirrorPaneDrop(spawning: spawning,
                                          expectsSessionRestart: bridge?.expectsSessionRestart == true) {
                    case .failedOpen:
                        if bridge?.sawAttachPending == true {
                            onFailure(isDaemon ? "This Mac's session service did not finish opening the session."
                                               : "\(machineName) did not finish opening the session.", false)
                        } else {
                            onFailure(isDaemon ? "Could not reach this Mac's session service."
                                               : "Could not reach \(machineName). Is its live mirror on?", false)
                        }
                    case .sessionRestarted:
                        // Restarted in place (a removed worktree's move, an account switch, Restart):
                        // the new shim already runs, so re-attach without showing the drop.
                        logger.notice("[mirror-pane] session restarted on \(machineName, privacy: .public); re-attaching \(session.resumeId, privacy: .public)")
                        if isDaemon { session.hostAnnouncesSessionRestarts = true }
                        Task { @MainActor [weak session, weak bridge] in
                            // Skip when something else already re-attached this pane.
                            guard let session, let bridge, session.mirrorBridge === bridge else { return }
                            SessionStore.shared?.restartSession(session.id, notifyDaemon: false)
                        }
                    case .disconnected:
                        session.connection.status = .reconnectFailed
                        session.isThinking = false
                        session.isAsking = false
                        session.isWaiting = false
                        // Only a restart the daemon announced re-attaches on its own: any other drop
                        // may be a stop made elsewhere, which must not be undone. launchd starts the
                        // new build; `ensureRunning` asks launchd before starting one itself.
                        if bridge?.expectsRestart == true {
                            if isDaemon {
                                Task { @MainActor [weak session] in
                                    guard await DaemonSupervisor.ensureRunning(), let session,
                                          session.connection.status == .reconnectFailed else { return }
                                    logger.notice("[mirror-pane] session service restarted; re-attaching \(session.resumeId, privacy: .public)")
                                    SessionStore.shared?.restartSession(session.id, notifyDaemon: false)
                                }
                            } else if let target = session.origin.mirrorTarget {
                                // Another Mac's daemon: wait for its listener, since re-attaching puts the
                                // pane back in `.spawning`, where a refused connection closes it.
                                let waiting = ConnectionStatus.awaitingRestart(machine: machineName)
                                session.connection.status = waiting
                                Task { @MainActor [weak session] in
                                    let deadline = Date().addingTimeInterval(RestartReattach.budget)
                                    while Date() < deadline {
                                        guard session?.connection.status == waiting else { return }
                                        if await RestartReattach.listenerIsUp(host: target.host, port: target.port,
                                                                              timeout: RestartReattach.interval) {
                                            guard let current = session, current.connection.status == waiting else { return }
                                            logger.notice("[mirror-pane] \(machineName, privacy: .public) is back; re-attaching \(current.resumeId, privacy: .public)")
                                            // The new daemon starts with no sessions; one that still holds it ignores `open`.
                                            current.pendingMirrorOpen = .resume
                                            SessionStore.shared?.restartSession(current.id, notifyDaemon: false)
                                            return
                                        }
                                        try? await Task.sleep(for: .seconds(RestartReattach.interval))
                                    }
                                    guard let current = session, current.connection.status == waiting else { return }
                                    logger.notice("[mirror-pane] \(machineName, privacy: .public) did not come back within \(Int(RestartReattach.budget))s")
                                    current.connection.status = .reconnectFailed
                                }
                            }
                        }
                    }
                }
                // Our own Stop Session: `stopSession` replays this only if the stop fails.
                if session.isStopping {
                    session.dropHeldByStop = showDrop
                } else {
                    showDrop()
                }
            }
        }
        session.connection.onRetry = { [weak session] in
            guard let session else { return }
            // Re-attach only: a dropped connection is not a reason to restart the daemon's CLI.
            // After an announced restart the other Mac holds no sessions, so ask it to resume.
            if !isDaemon, session.mirrorBridge?.expectsRestart == true { session.pendingMirrorOpen = .resume }
            SessionStore.shared?.restartSession(session.id, notifyDaemon: false)
        }
        session.mirrorBridge = bridge
    }
}
