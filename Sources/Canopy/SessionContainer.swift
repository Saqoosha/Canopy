import SwiftUI
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "SessionContainer")

/// Renders one `OpenSession` in the detail pane: WebView (CC extension) + the
/// status bar at the bottom + a connection-state overlay.
///
/// Only the active SessionContainer is mounted in the detail pane.
/// `WebViewContainer` swaps the WKWebView subview in-place when its bound
/// OpenSession changes (~10–30 ms), so DOM state and the shim connection
/// survive across session switches.
struct SessionContainer: View {
    @Bindable var session: OpenSession
    var onCrash: ((Int32) -> Void)?
    @State private var paneHeight: CGFloat = 0

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if session.origin.mirrorTarget != nil || session.isDaemonHosted {
                    MirrorPaneView(session: session) { message, ended in
                        session.lastFatalError = message
                        // The other-Mac banner; a local daemon failure takes the shim-crash path alone.
                        if !session.isDaemonHosted {
                            SessionStore.shared?.remoteAttachError = .init(message: message, offersSettings: !ended)
                        }
                        onCrash?(-2)
                    }
                    .overlay {
                        ConnectionOverlayView(
                            connectionState: session.connection,
                            title: session.isDaemonHosted
                                ? "Connection to This Mac's Session Lost"
                                : "Connection to \(session.statusBar.mirrorMachine ?? "the other Mac") Lost",
                            onBackToLauncher: {
                                SessionStore.shared?.replaceSessionWithLauncher(session.id)
                            },
                            onClose: {
                                SessionStore.shared?.closeLostSession(session.id)
                            }
                        )
                    }
                    .animation(.easeInOut(duration: 0.3), value: session.connection.isOverlayVisible)
                    .overlay { FileTransferOverlayView(receiver: session.fileTransfer) }
                    .animation(.easeInOut(duration: 0.2), value: session.fileTransfer.isOverlayVisible)
                } else {
                    WebViewContainer(
                        workingDirectory: session.origin.workingDirectory,
                        resumeSessionId: session.resumeId,
                        model: session.model,
                        effortLevel: session.effortLevel,
                        permissionMode: session.permissionMode,
                        sessionTitle: session.title,
                        statusBarData: session.statusBar,
                        remoteHost: session.origin.remoteHost,
                        customApi: session.customApi,
                        claudeAccount: session.claudeAccount,
                        connectionState: session.connection,
                        onCrash: { code in
                            logger.error("Session \(session.id.uuidString, privacy: .public) crashed (status \(code))")
                            session.status = .crashed(exitCode: code)
                            onCrash?(code)
                        },
                        boundSession: session
                    )
                    .overlay {
                        ConnectionOverlayView(
                            connectionState: session.connection,
                            onBackToLauncher: {
                                SessionStore.shared?.replaceSessionWithLauncher(session.id)
                            },
                            onClose: {
                                SessionStore.shared?.closeLostSession(session.id)
                            }
                        )
                    }
                    .animation(.easeInOut(duration: 0.3), value: session.connection.isOverlayVisible)
                }

                if session.terminal.isOpen, let folder = session.origin.localWorkingDirectory {
                    TerminalDrawer(terminal: session.terminal, workingDirectory: folder,
                                   maxHeight: paneHeight > 0 ? paneHeight - 160 : .infinity,
                                   onMention: {
                                       guard let webView = session.webView else { return }
                                       webView.deliver(TerminalMention.insertFrame(
                                           text: TerminalMention.mentionText(shellPath: TerminalMention.loginShellPath)))
                                       // The page retries focusing its composer until the webview has the keyboard.
                                       webView.window?.makeFirstResponder(webView)
                                   })
                }

                // Subagent activity is not rendered here: the extension draws
                // its own "N agents" pill in the composer.
                AccountLimitBanner(session: session)

                StatusBarView(data: session.statusBar)
            }

            // Starting overlay — covers the brief window between the user
            // clicking the row (selection swaps instantly) and the CC
            // extension's webview rendering its first frame. Without this,
            // the user sees a blank pane for 1–3 s and wonders if the click
            // landed.
            if case .spawning = session.status {
                SpawningOverlay(
                    headline: session.origin.mirrorTarget != nil
                        ? "Attaching to \(session.statusBar.mirrorMachine ?? "remote Mac")…"
                        : "Starting \(session.title)…",
                    detail: session.project
                )
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: session.status == .spawning)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { paneHeight = $0 }
        .task(id: session.id) {
            // Boot the spawning state regardless of how the OpenSession was
            // created. Flip to .live a short delay after the webview HTML
            // load — long enough to mask the first paint, short enough that
            // the user perceives the click as instant. A mirror session's
            // bridge flips it on `attach_ok`; do not race that.
            guard session.origin.mirrorTarget == nil, !session.isDaemonHosted else { return }
            try? await Task.sleep(for: .seconds(1.2))
            await MainActor.run {
                if case .spawning = session.status {
                    session.status = .live
                }
            }
        }
    }
}

/// The pane's "something is starting" screen: spinner, one headline, one
/// detail line.
///
/// Not private, and takes its text rather than composing it, because the
/// launcher shows the SAME screen while it prepares a worktree — naming the
/// branch, checking it out, cloning the ignored files. Those steps happen
/// BEFORE a session can exist (the worktree path is not known until the branch
/// is named), so they cannot be reported by a session's own overlay; but they
/// are the same kind of wait, in the same place on screen, and a second
/// spinner built beside this one would drift from it.
struct SpawningOverlay: View {
    let headline: String
    let detail: String

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(headline)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                // Keep the same line count as TeleportOverlay so the
                // spinner doesn't jump during the transition.
                Text(" ")
                    .font(.callout)
            }
        }
    }
}
