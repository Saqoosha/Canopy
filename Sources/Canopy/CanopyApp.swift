import Network
import os.log
import Sparkle
import SwiftUI
import UserNotifications

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "App")

struct CanopyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.openWindow) private var openWindow

    @State private var sidebarStore = SessionStore.makeRestored()

    var body: some Scene {
        WindowGroup(id: "main") {
            NavigationSplitView {
                Sidebar(store: sidebarStore)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 360)
            } detail: {
                Detail(store: sidebarStore)
            }
            .navigationSplitViewStyle(.balanced)
            // The launch-restore snapshot is applied HERE, after this window's
            // first render, and nowhere earlier — the store must be empty at
            // that render or the sidebar-toggle button comes up dead (26.6)
            // and misplaced (27.0). The measurements and the queue-drain
            // anchor this replaced are on `SessionStore.makeRestored()`.
            .task { sidebarStore.applyPendingRestore() }
            // Started here rather than in `applicationDidFinishLaunching`.
            // The old reason given — that the delegate callback runs before
            // SwiftUI builds the scene — is FALSE and has been deleted rather
            // than annotated: it fires after the first render (measured while
            // debugging the entry-file sweep, PR #149). What is true is that
            // this is the point where the store is unambiguously alive and in
            // hand, with no `SessionStore.shared` lookup. Fires once per
            // window; `startMacroPad` is idempotent.
            .task { appDelegate.startMacroPad(store: sidebarStore) }
            // Same reasoning as the MacroPad task above: fires once per
            // window, `startRosterPublisher` is idempotent.
            .task { appDelegate.startRosterPublisher(store: sidebarStore) }
            .task { appDelegate.startMirrorServer(store: sidebarStore) }
            .task { await appDelegate.startDaemonControl(store: sidebarStore) }
            .task { appDelegate.startRemoteRosterWatcher(store: sidebarStore) }
            // Reads ~/.claude/sessions for the names other Claude sessions use
            // to message these ones. Idempotent, so a re-run of this .task is
            // harmless; it watches and polls for the process lifetime.
            .task { PeerNameStore.shared.start() }
            .sheet(item: Binding(
                get: { sidebarStore.renameTarget },
                set: { if $0 == nil { sidebarStore.cancelRename() } }
            )) { target in
                RenameSessionSheet(
                    target: target,
                    onCommit: { sidebarStore.commitRename(target, to: $0) },
                    onCancel: { sidebarStore.cancelRename() }
                )
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 800)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    appDelegate.updaterController.updater.checkForUpdates()
                }
            }
            // File menu: browser-style — New Session / Open Folder above the
            // Close pair. SwiftUI's auto-generated "Close" item is suppressed
            // by the empty `.saveItem` / `.printItem` replacements below.
            CommandGroup(replacing: .newItem) {
                Button("New Session") {
                    if sidebarStore.panes.isEmpty {
                        sidebarStore.select(.launcher)
                    } else {
                        sidebarStore.openLauncherInFocusedPane()
                    }
                }
                .keyboardShortcut("n")
                Button("New Session Without Folder") {
                    sidebarStore.openLauncherWithoutFolder()
                    // With no window, nothing reads the request until the next launcher.
                    showMainWindow()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Open Folder…") {
                    sidebarOpenFolder()
                }
                .keyboardShortcut("o")
                Button("Find Session…") {
                    sidebarStore.searchFocusRequest += 1
                }
                .keyboardShortcut("f")
                Divider()
                // The actual handler is the keyDown monitor (handleCloseShortcut
                // here is only reached on mouse click). It closes the focused
                // pane, or the window from a lone launcher.
                Button("Close Pane") {
                    handleCloseShortcut()
                }
                .keyboardShortcut("w")
                // Cmd+W keeps the session; this is the key that ends it. Not
                // consumed by the Cmd+W monitor, which matches plain Command only.
                Button("Stop Session") {
                    sidebarStore.stopFocusedPaneSession()
                }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(sidebarStore.focusedPaneStoppableSession == nil)
                Button("Close Window") {
                    if let key = NSApp.keyWindow, isCanopyWindow(key) {
                        windowCloseOnly(key)
                    } else {
                        NSApp.keyWindow?.performClose(nil)
                    }
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            }
            // SwiftUI auto-injects a "Close" item with Cmd+W under the
            // .saveItem placement (and another under .printItem on some
            // macOS versions), duplicating our File > Close Session. We
            // have no Save / Revert / Print UX, so empty replacements are
            // the cleanest way to suppress those auto items.
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .printItem) {}
            CommandGroup(replacing: .windowList) {
                Button("Show Main Window") {
                    showMainWindow()
                }
                .keyboardShortcut("0", modifiers: .command)
                Divider()
                // Cmd+1..9 — focus the N-th pane (browser-tab semantics).
                // Grayed out when fewer than N panes exist so the shortcut
                // never lands on a phantom pane.
                ForEach(1...9, id: \.self) { idx in
                    Button("Focus Pane \(idx)") {
                        focusPane(at: idx - 1)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(idx)")), modifiers: .command)
                    .disabled(!sidebarStore.panes.indices.contains(idx - 1))
                }
            }
            CommandMenu("Panes") {
                Button("Focus Previous Pane") {
                    sidebarStore.moveFocus(delta: -1, wrap: true)
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(sidebarStore.panes.count < 2)

                Button("Focus Next Pane") {
                    sidebarStore.moveFocus(delta: +1, wrap: true)
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(sidebarStore.panes.count < 2)

                Divider()

                // Ctrl+` as in VS Code. The key is handled by the Cmd+W
                // monitor; this sets the menu's label.
                Button("Toggle Terminal") {
                    sidebarStore.toggleFocusedPaneTerminal()
                }
                .keyboardShortcut("`", modifiers: .control)
                .disabled(!sidebarStore.canToggleFocusedPaneTerminal)

                Divider()

                Button("Load Previous Session") {
                    sidebarStore.cycleFocusedPaneSession(delta: -1)
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(!sidebarStore.canCycleFocusedPaneSession)

                Button("Load Next Session") {
                    sidebarStore.cycleFocusedPaneSession(delta: +1)
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(!sidebarStore.canCycleFocusedPaneSession)

                // Sessions that need you, then ones finished and unseen.
                Button("Jump to Next Session Needing Attention") {
                    sidebarStore.jumpToAttentionSession(delta: +1)
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(sidebarStore.attentionSessionIds.isEmpty)

                Button("Jump to Previous Session Needing Attention") {
                    sidebarStore.jumpToAttentionSession(delta: -1)
                }
                .keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(sidebarStore.attentionSessionIds.isEmpty)

                Divider()

                // Cmd+Ctrl+1..9 — show the N-th visible open row: load it
                // into the focused pane, OR (if the session already lives
                // in another pane, honoring the one-session-one-pane
                // invariant) jump focus to that other pane, OR (if there
                // is no focused pane yet — user just closed the last one)
                // seed the first pane via openInFocusedPane's empty-panes
                // branch. Menu label says "Show …" rather than "Load …
                // into Pane" so the focus-jump case doesn't read as broken.
                // Cmd+Shift+3..6 conflict with macOS screenshot shortcuts,
                // and Cmd+Opt+arrows already move pane focus, so Cmd+Ctrl
                // is the cleanest unused modifier here.
                //
                // `visible` cached once so the 9-item ForEach doesn't walk
                // visibleRows (recents + cloud + dedupe + sort + filter)
                // per menu re-evaluation × 9.
                let visible = visibleOpenSessionIds
                ForEach(1...9, id: \.self) { idx in
                    Button("Show Session \(idx)") {
                        loadSessionIntoFocusedPane(sidebarIndex: idx - 1)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(idx)")), modifiers: [.command, .control])
                    .disabled(!visible.indices.contains(idx - 1))
                }
            }

            CommandMenu("MacroPad") {
                MacroPadCommands()
            }

            #if DEBUG
            CommandMenu("Debug") {
                Button("Mirror Focused Session") {
                    if let session = sidebarStore.activeSession {
                        MirrorSessionWindow.open(for: session)
                    }
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(sidebarStore.activeSession?.shim == nil)
                Button("Attach to Remote Session…") { MirrorAttachWindow.promptAndOpen() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
            }
            #endif
        }

        Settings {
            SettingsView()
        }
        .windowResizability(.contentMinSize)
    }

    // MARK: - Sidebar shell helpers

    private func focusPane(at index: Int) {
        // Cmd+1..9: move focus to the N-th pane. Out-of-range is a no-op
        // (the menu button is also disabled, but guard here for safety).
        guard sidebarStore.panes.indices.contains(index) else { return }
        sidebarStore.setFocusedPaneIndex(index)
    }

    /// Sidebar's visible open session IDs, in the order they appear. Drives
    /// Cmd+Ctrl+1..9's target lookup and per-item enable state.
    ///
    /// Launcher rows sit in the same Open block and are deliberately skipped:
    /// this shortcut loads a session INTO the focused pane, and a launcher has
    /// nothing to load. So N here counts session rows, not visual positions —
    /// Cmd+1..9 is the one that counts panes.
    private var visibleOpenSessionIds: [UUID] {
        let openRows = sidebarStore.visibleRows.filter(\.isOpen)
        return sidebarStore.openSections(openRows).flatMap(\.rows).compactMap { row in
            if case .open(let s) = row { return s.id } else { return nil }
        }
    }

    private func loadSessionIntoFocusedPane(sidebarIndex: Int) {
        // Cmd+Ctrl+1..9: show the N-th visible open row — load into the
        // focused pane, OR jump focus to whichever pane already hosts it,
        // OR seed the first pane if the user closed the last one. All
        // three cases are `openInFocusedPane`'s branches; we don't guard
        // panes.isEmpty here so the seed path stays keyboard-reachable.
        // Out-of-range sidebar index is a no-op (menu is also disabled).
        let visible = visibleOpenSessionIds
        guard visible.indices.contains(sidebarIndex) else { return }
        sidebarStore.openInFocusedPane(visible[sidebarIndex])
    }

    private func showMainWindow() {
        if let main = NSApp.windows.first(where: { isCanopyWindow($0) }) {
            main.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            // Window was closed and the SwiftUI WindowGroup released it —
            // ask the scene to spawn a fresh one.
            openWindow(id: "main")
        }
    }

    private func sidebarOpenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Through the same retirement map the Picker applies — this path can run
        // before any launcher pane has mounted, so it cannot rely on that write-back.
        let model = UserDefaults.standard.string(forKey: "launcher.model")
            .flatMap { $0.isEmpty ? nil : $0 }
            .map(LauncherView.migratingRetiredModel)
        let effort = UserDefaults.standard.string(forKey: "launcher.effortLevel").flatMap { $0.isEmpty ? nil : $0 }
        // Use the same recents-default preference as sidebar reopens —
        // bypassing it here would leave the menu's "Open Folder…" entry as
        // the one place that ignored Settings → Default for Recents.
        sidebarStore.openNew(
            directory: url,
            model: model,
            effortLevel: effort,
            permissionMode: CanopySettings.shared.defaultPermissionMode
        )
    }
}

// MARK: - Window close interception

/// Cmd+W behaviour (browser-style): with 2+ panes, close the focused
/// pane; otherwise fall through to the single-pane legacy path
/// (non-main window → active session → main window).
/// Shared by the SwiftUI File > Close Session menu button and the
/// AppDelegate keyDown monitor so both paths stay in lockstep.
@MainActor
func handleCloseShortcut() {
    // Non-Canopy window (Settings, Sparkle alert): close it first — the
    // keyDown monitor must handle this because File > Close is suppressed.
    if let key = NSApp.keyWindow, !isCanopyWindow(key) {
        logger.debug("Cmd+W: non-Canopy window, performClose")
        key.performClose(nil)
        return
    }
    guard let store = SessionStore.shared else {
        if let key = NSApp.keyWindow, isCanopyWindow(key) {
            windowCloseOnly(key)
        }
        return
    }
    // Same rule as the header's close X, so Cmd+W never means "close the
    // session" on one pane and "close the pane" on two. A lone session pane
    // closes to the launcher; "Close session" stays in the X's pull-down.
    if store.paneShowsCloseButton(at: store.focusedPaneIndex) {
        logger.debug("Cmd+W: closing focused pane at \(store.focusedPaneIndex)")
        store.closePane(at: store.focusedPaneIndex)
    } else {
        legacyCloseAction()
    }
}

/// Cmd+W with nothing closable in the strip (a lone launcher, or no pane):
/// close the focused non-main window first (Settings, Sparkle alert),
/// otherwise the active session if one is somehow selected, otherwise the
/// main window itself.
@MainActor
func legacyCloseAction() {
    if let key = NSApp.keyWindow, !isCanopyWindow(key) {
        key.performClose(nil)
        return
    }
    if let store = SessionStore.shared, let active = store.activeSession {
        logger.debug("Cmd+W: closing active session id=\(active.id.uuidString, privacy: .public)")
        store.closeSession(active.id, keepingFailure: false)
    } else if let key = NSApp.keyWindow, isCanopyWindow(key) {
        logger.debug("Cmd+W: no active session, windowCloseOnly")
        windowCloseOnly(key)
    }
}

/// Whether a window is a Canopy app window (not a panel, settings, etc.).
/// SwiftUI's `WindowGroup(id: "main")` doesn't always preserve the literal
/// identifier — observed values in the wild include `main`, `main-AppWindow-1`,
/// and the same series for the AppKit autosave name. Settings is its own
/// scene with a `com_apple_SwiftUI_Settings_window` identifier, the Sparkle
/// updater alert is an `NSPanel`. Match permissively on either signal.
@MainActor
func isCanopyWindow(_ window: NSWindow) -> Bool {
    guard window.styleMask.contains(.titled),
          !window.isKind(of: NSPanel.self)
    else { return false }
    let id = window.identifier?.rawValue ?? ""
    let autosave = window.frameAutosaveName
    return id == "main"
        || id.hasPrefix("main-AppWindow")
        || autosave.hasPrefix("main-AppWindow")
}

/// Close or hide the window without touching any sessions. Browser-style:
/// the red title-bar button and Cmd+Shift+W always operate on the *window*,
/// never on individual sessions. If background shims are still running we
/// hide so Cmd+0 can bring the window back; if nothing is running we let
/// the window actually close.
///
/// Uses `window.close()` for the close path (bypasses delegate) so this is
/// safe to call from `windowShouldClose` without re-entering the proxy.
@MainActor
func windowCloseOnly(_ window: NSWindow) {
    if AppDelegate.isTerminating {
        window.close()
        return
    }
    if ShimProcess.hasActiveSession {
        logger.debug("Window: hiding (background sessions still running)")
        window.orderOut(nil)
    } else {
        logger.debug("Window: closing (no active sessions)")
        window.close()
    }
}

/// Proxy that intercepts windowShouldClose to hide windows instead of closing them.
/// Fallback layer — the close button override is the primary mechanism.
@MainActor
final class WindowDelegateProxy: NSObject, NSWindowDelegate {
    weak var originalDelegate: (any NSWindowDelegate)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if AppDelegate.isTerminating {
            return originalDelegate?.windowShouldClose?(sender) ?? true
        }
        // Defensive fallback only. Cmd+W is intercepted upstream by the
        // global keyDown monitor; the red button and Cmd+Shift+W call
        // `windowCloseOnly` directly. If something else manages to invoke
        // `performClose(_:)` on a Canopy window, fall back to
        // window-only behaviour to avoid surprising session loss.
        logger.debug("windowShouldClose: unexpected performClose path, windowCloseOnly")
        windowCloseOnly(sender)
        return false
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(NSWindowDelegate.windowShouldClose(_:)) {
            return true
        }
        return originalDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        return originalDelegate
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    private var configuredWindows = NSHashTable<NSWindow>.weakObjects()
    private var delegateProxies: [ObjectIdentifier: WindowDelegateProxy] = [:]
    private let sleepGuard = SleepGuard { SessionStore.shared?.openSessions ?? [] }

    /// Drives the external MacroPad. Created once, on the first window's
    /// `.task`, and kept for the process lifetime — it also owns the
    /// unread-session bookkeeping the sidebar dot reads, so it runs whether
    /// or not a pad is ever plugged in.
    private var macroPad: MacroPadController?

    @MainActor
    func startMacroPad(store: SessionStore) {
        guard macroPad == nil else { return }
        let controller = MacroPadController(store: store)
        macroPad = controller
        controller.start()
        let badge = DockBadge(store: store)
        dockBadge = badge
        badge.start()
    }

    /// Started alongside `macroPad`, whose unread bookkeeping it reads.
    private var dockBadge: DockBadge?

    /// Publishes this Mac's panes to the roster relay. Created once, on the
    /// first window's `.task`, the same way and for the same reason as
    /// `macroPad` above: `applicationDidFinishLaunching` runs before the
    /// store is unambiguously alive and in hand, and this is idempotent so a
    /// second window's `.task` is harmless.
    private var rosterPublisher: RosterPublisher?
    private var remoteRosterWatcher: RemoteRosterWatcher?
    private var mirrorServer: MirrorServer?
    private var mirrorActivationObserver: NSObjectProtocol?
    private var daemonControl: ControlClient?

    /// Connects to this Mac's daemon, starting it if needed, and keeps the Open
    /// list in step with it. Same probe guard as the other `.task`s: it launches
    /// a process and opens a socket.
    @MainActor
    func startDaemonControl(store: SessionStore) async {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else { return }
        #endif
        guard daemonControl == nil else { return }
        let client = ControlClient(endpoint: .unix(path: DaemonPaths.current), token: nil)
        client.onSessionState = { [weak store] rows, complete, reaped in
            store?.applyDaemonSessions(rows, complete: complete, reaped: reaped)
        }
        client.onShowSession = { [weak store] show in store?.showSession(show) }
        client.onTypeMessage = { [weak store, weak client] message in
            Task { @MainActor in
                let failure = await store?.typeIntoPane(message) ?? nil
                var params: [String: Any] = ["id": message.id]
                if let failure { params["failure"] = failure }
                _ = await client?.request("message_typed", params)
            }
        }
        client.onUpgradeState = { state in
            PendingUpdate.shared.state = state
            // A daemon running the build it was waiting for means the restart landed.
            if state.pendingBuild == nil { PendingUpdate.shared.restarting = false }
        }
        daemonControl = client
        store.daemonControl = client
        _ = await DaemonSupervisor.ensureRunning()
        client.start()
        store.startSlackThreadRefresh()
    }

    /// Same probe guard as `startRosterPublisher`, for the same reason: this
    /// `.task` runs before `applicationDidFinishLaunching` exits the probe,
    /// and it reads the relay secret and opens sockets.
    @MainActor
    func startRemoteRosterWatcher(store: SessionStore) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else { return }
        #endif
        guard remoteRosterWatcher == nil else { return }
        let watcher = RemoteRosterWatcher(store: store, settings: CanopySettings.shared)
        remoteRosterWatcher = watcher
        watcher.start()
    }

    /// Keeps the live-mirror listener in step with Settings and with this Mac's Tailscale address.
    @MainActor
    func startMirrorServer(store: SessionStore) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else { return }
        #endif
        guard mirrorActivationObserver == nil else { return }
        trackMirrorSettings(store: store)
        // Tailscale can come up after launch, so re-check whenever Canopy comes forward.
        mirrorActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncMirrorServer(store: store) }
        }
    }

    /// One tracker at a time: it re-arms only from its own `onChange`.
    @MainActor
    private func trackMirrorSettings(store: SessionStore) {
        let settings = CanopySettings.shared
        withObservationTracking {
            _ = settings.mirrorEnabled
            _ = settings.mirrorPort
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trackMirrorSettings(store: store) } }
        }
        syncMirrorServer(store: store)
    }

    @MainActor
    private func syncMirrorServer(store: SessionStore) {
        let settings = CanopySettings.shared
        // The daemon listens on this port now and holds the sessions a client would attach to;
        // Settings reads its status over the control connection (`mirror_status`).
        guard !OpenSession.localSessionsRunInDaemon else {
            mirrorServer?.stop()
            mirrorServer = nil
            return
        }
        guard settings.mirrorEnabled, let port = UInt16(exactly: settings.mirrorPort), port != 0 else {
            mirrorServer?.stop()
            mirrorServer = nil
            MirrorServerStatus.shared.state = .off
            return
        }
        var host = MirrorAccess.tailscaleIPv4()
        #if DEBUG
        // Developer override for loopback testing, e.g. `CANOPY_MIRROR_LISTEN=127.0.0.1`.
        if let raw = ProcessInfo.processInfo.environment["CANOPY_MIRROR_LISTEN"] {
            if IPv4Address(raw) != nil { host = raw } else { logger.error("CANOPY_MIRROR_LISTEN is not an IPv4 literal: \(raw, privacy: .public)") }
        }
        #endif
        guard let host else {
            mirrorServer?.stop()
            mirrorServer = nil
            MirrorServerStatus.shared.state = .noTailscale
            return
        }
        // Cancelling a listener is asynchronous: restarting one that is still binding the same address hits EADDRINUSE.
        if let server = mirrorServer, let current = server.boundAddress ?? server.pendingAddress, current.host == host, current.port == port { return }
        guard let token = MirrorAccess.token(createIfMissing: true) else {
            mirrorServer?.stop()
            mirrorServer = nil
            MirrorServerStatus.shared.state = .noPassword
            return
        }
        let server = mirrorServer ?? MirrorServer(store: store, token: token)
        mirrorServer = server
        server.start(host: host, port: port)
    }

    @MainActor
    func startRosterPublisher(store: SessionStore) {
        // **The probe must not reach the relay, and until this guard it did.**
        // `SidebarLogicProbe.runIfRequested()` sits in
        // `applicationDidFinishLaunching`, and the note in "Running Tests"
        // reads as though that is early enough to keep a probe run out of
        // every credentialed path. It is not: this call is a `.task` on the
        // `WindowGroup`, which SwiftUI runs BEFORE that delegate callback —
        // the same ordering `makeRestored()` already guards against, for the
        // same reason.
        //
        // Two things happened on every local probe run, measured 2026-09-10
        // across fifteen launches. `RosterPublisher.sharedSecret()` read
        // `sh.saqoo.Canopy.roster`, and a Debug build's designated
        // requirement does not match the ACL the installed Release owns, so
        // macOS raised a keychain prompt each time — correctly. And whenever
        // one was allowed, the probe CONNECTED, publishing under
        // `MachineIdentity.stableId()`, which is the `IOPlatformUUID` and
        // therefore the same machine id as the real Canopy: two publishers
        // fighting over one roster, which the phone sees as the session list
        // flickering. Approving the prompt is the worse outcome of the two,
        // because it silences the only signal that this is happening.
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else {
            return
        }
        #endif
        guard rosterPublisher == nil else { return }
        // The daemon holds this Mac's sessions and publishes them; a second
        // publisher under the same machine id would fight it over one roster.
        guard !OpenSession.localSessionsRunInDaemon else {
            logger.notice("roster: left to the daemon, which holds this Mac's sessions (its own log says whether it publishes)")
            return
        }
        let publisher = RosterPublisher(store: store, settings: CanopySettings.shared)
        rosterPublisher = publisher
        publisher.start()
        RosterRouting.install(on: publisher, store: store)
    }

    /// UserDefaults key holding the last main-window frame. We persist
    /// this ourselves rather than relying on AppKit's autosave because
    /// SwiftUI's `WindowGroup(id: "main")` assigns each fresh window
    /// instance its own internal autosave name (`main-AppWindow-1`,
    /// `-2`, ...), so a close + Cmd+0 round-trip
    /// keeps creating new keys and never restores the user's frame.
    private let savedFrameKey = "canopy.mainWindowFrame"

    /// Minimum sane size for a restored frame. Sub-minimum frames are
    /// dropped on read AND skipped on save, otherwise a transient
    /// teardown frame would persist and then silently fail to restore.
    private let minRestoredSize = NSSize(width: 600, height: 400)

    /// Set during app termination to bypass hide-on-close behavior.
    static var isTerminating = false

    /// Local event monitor that intercepts Cmd+W on the main window before
    /// AppKit dispatches it to `performClose(_:)`. Without this, Cmd+W flashes
    /// the red title-bar button (because performClose simulates a button click)
    /// even when we end up just closing the active session. Catching the
    /// keyDown here keeps the title bar still.
    private var cmdWMonitor: Any?
    private var paneFocusClickMonitor: Any?
    private var paneHeaderContextMenuMonitor: Any?
    private var keyTypingMonitor: Any?

    // NOTE: there is deliberately NO app-wide didResizeNotification observer
    // feeding pane state. An earlier iteration distributed manual window-
    // resize deltas into pane preferredWidths from such an observer, which
    // produced a runaway growth feedback loop (distribute grows panes,
    // SwiftUI grows the window to fit, observer sees the growth as a manual
    // drag, distributes again, forever). WeightedPaneLayout derives visual
    // pane widths from the proposed bounds, so manual resize needs no state
    // change; weights are re-synced to visual widths at every pane-list
    // mutation and at divider-drag start via
    // SessionStore.normalizePaneWeightsToVisualWidths(). The per-window
    // frame-persistence observer in configureCanopyWindow is separate and
    // only saves the frame.

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        SidebarLogicProbe.runIfRequested()
        #endif
        NSWindow.allowsAutomaticWindowTabbing = false
        requestNotificationPermission()

        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeMain(_:)),
            name: NSWindow.didBecomeMainNotification, object: nil
        )

        installCmdWMonitor()
        installPaneFocusClickMonitor()
        installPaneHeaderContextMenuMonitor()
        installKeyTypingMonitor()
        KeepAliveCoordinator.shared.start()
        // Sessions this process still runs itself (SSH remote, Debug without a daemon).
        sleepGuard.start()
        AwakeStatus.shared.start()
        GPUProcessReaper.start()
        Task.detached(priority: .utility) { WebViewContainer.sweepDeadEntryDirectories() }
        DaemonRegistration.ensureRegistered()
        // The sidebar's usage bars have no writer until a shim runs, so a
        // launch that opens on the launcher showed none (see
        // `ClaudeUsageDirect`). Here rather than in a `.task` on the
        // `WindowGroup`: this runs AFTER `runIfRequested()` has exited a probe
        // run, so it needs no `CANOPY_RUN_LOGIC_PROBE` guard of its own.
        Task {
            await ClaudeUsageDirect.refreshLocalAccount()
            await ClaudeUsageDirect.refreshOtherAccounts()
        }
        // Shims fetch only on turn activity, so with every session idle the
        // bars froze while another Mac or the web app spent the same quota.
        // Skips any account whose numbers arrived recently, so an active session
        // costs no extra request. The run loop keeps the timer alive.
        Timer.scheduledTimer(withTimeInterval: ClaudeUsageDirect.idleRefreshInterval, repeats: true) { _ in
            Task { @MainActor in
                let window = ClaudeUsageDirect.idleSkipWindow
                await ClaudeUsageDirect.refreshLocalAccount(skipIfAppliedWithin: window)
                await ClaudeUsageDirect.refreshOtherAccounts(skipIfAppliedWithin: window)
            }
        }

        // SwiftUI may make the first window main before our observer is
        // registered, in which case `didBecomeMainNotification` fires
        // before this point and we miss the chance to install the close
        // proxy / restore the saved frame. Sweep existing windows here.
        for window in NSApp.windows where isAppWindow(window) {
            configureCanopyWindow(window)
        }
    }

    /// Install a `.keyDown` local monitor that swallows Cmd+W on Canopy
    /// windows. The monitor runs before responder-chain dispatch, so neither
    /// `performClose(_:)` nor the SwiftUI menu's keyEquivalent ever fires —
    /// we route the keystroke straight to our session/window logic.
    /// Cmd+Shift+W (Close Window) is NOT consumed.
    private func installCmdWMonitor() {
        guard cmdWMonitor == nil else { return }
        cmdWMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Ctrl+` (Toggle Terminal), whichever view holds the keyboard.
            if SessionTerminal.isToggleChord(modifiers: event.modifierFlags,
                                             characters: event.charactersIgnoringModifiers,
                                             isRepeat: event.isARepeat),
               let window = event.window, isCanopyWindow(window),
               let store = SessionStore.shared, store.canToggleFocusedPaneTerminal {
                store.toggleFocusedPaneTerminal()
                return nil
            }
            guard modifiers == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "w"
            else { return event }
            guard NSApp.keyWindow != nil else { return event }

            logger.debug("Cmd+W intercepted (pre-performClose)")
            handleCloseShortcut()
            return nil // consume — no flash
        }
    }

    /// Which pane a mouse event landed in, and where inside that pane.
    ///
    /// Shared by the two monitors that hit-test the detail column — left
    /// mouse-down (pane focus, the close X, header rename) and right
    /// mouse-down (the pane header's context menu). They cannot be allowed to
    /// disagree about where a pane starts, and the only way to guarantee that
    /// is one call to `PaneLayoutMetrics.paneWidths`: the same function
    /// `WeightedPaneLayout` places the panes with.
    private struct PaneHit {
        let index: Int
        let paneWidth: CGFloat
        /// Origin top-left, y growing DOWN — the space
        /// `PaneHeaderStrip.closeButtonHitRect(paneWidth:)` is written in.
        ///
        /// `x` is pane-local. `y` is content-view-local, and equals pane-local
        /// only because `Detail.swift` puts every pane flush to the window top
        /// — the first of `closeButtonHitRect`'s unenforced preconditions, and
        /// the one that silently moves this whole rect if it is ever broken.
        let local: CGPoint
        /// Kept only so the close-X log line can report what the sidebar
        /// measured as; nothing branches on it.
        let sidebarWidth: CGFloat
    }

    /// Resolve `event` to a pane, or nil when it is not a Canopy window, no
    /// pane exists, or the click landed in the sidebar.
    private static func paneHit(for event: NSEvent) -> (store: SessionStore, hit: PaneHit)? {
        guard let window = event.window, isCanopyWindow(window),
              let store = SessionStore.shared,
              !store.panes.isEmpty else { return nil }

        // Click location in window coordinates (bottom-left origin).
        let loc = event.locationInWindow
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let clickX = loc.x
        let clickYFromTop = contentHeight - loc.y

        // Only route clicks inside the detail column area.
        let sidebar = PaneWindowSizer.measuredSidebarWidthTrustingCollapse(in: window)
        guard clickX > sidebar else { return nil }

        // preferredWidth is a weight. Use the same layout algorithm
        // (WeightedPaneLayout via PaneLayoutMetrics) as Detail.swift
        // so click hit-testing exactly matches the visual layout.
        let contentWidth = window.contentView?.bounds.width ?? window.frame.width
        let detailW = max(0, contentWidth - sidebar)
        let widths = PaneLayoutMetrics.paneWidths(
            detailWidth: detailW,
            weights: store.panes.map(\.preferredWidth),
            dividerWidth: SessionStore.paneDividerWidth,
            minimumWidth: SessionStore.paneMinDragWidth
        )
        var xCursor = sidebar
        for index in store.panes.indices {
            let paneW = index < widths.count ? widths[index] : 0
            let paneEnd = xCursor + paneW
            if clickX >= xCursor && clickX < paneEnd {
                return (store, PaneHit(
                    index: index,
                    paneWidth: paneW,
                    local: CGPoint(x: clickX - xCursor, y: clickYFromTop),
                    sidebarWidth: sidebar
                ))
            }
            xCursor = paneEnd + SessionStore.paneDividerWidth
        }
        return nil
    }

    /// Whether a press in a pane header is one AppKit will not handle as
    /// title-bar chrome, so the monitor must: the window drag, and the
    /// title-bar double-click.
    ///
    /// True when the view under the press lies inside the content view. With
    /// a session pane open, dragging its header moved nothing, at y 12 and
    /// y 38, although the hit view (an `NSHostingView`) answered
    /// `mouseDownCanMoveWindow == true` (measured 2026-11-20), so that
    /// property cannot pick out the presses AppKit will not drag. A press
    /// whose hit view lies outside the content view — the traffic lights,
    /// the frame's resize edge (`NSThemeFrame` at y 1, measured) — is left
    /// to AppKit.
    private static func headerPressIsUnhandledChrome(_ event: NSEvent, yFromTop: CGFloat) -> Bool {
        guard yFromTop >= 0, yFromTop < PaneHeaderStrip.height,
              let content = event.window?.contentView,
              let frameView = content.superview,
              // hitTest takes superview coordinates; the frame view has
              // none, so that is window coordinates.
              let hit = frameView.hitTest(event.locationInWindow) else { return false }
        return hit.isDescendant(of: content)
    }

    /// What a title-bar double-click does, per System Settings → Desktop &
    /// Dock → "Double-click a window's title bar to". `UserDefaults.standard`
    /// reads the global domain where that setting lives; an unset key falls
    /// back to the older `AppleMiniaturizeOnDoubleClick` bool. "Fill" falls
    /// to `zoom`, the nearest public call.
    private static func performTitleBarDoubleClick(on window: NSWindow) {
        let defaults = UserDefaults.standard
        let action = defaults.string(forKey: "AppleActionOnDoubleClick")
            ?? (defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? "Minimize" : "Maximize")
        switch action {
        case "Minimize": window.miniaturize(nil)
        case "None": break
        default: window.zoom(nil)
        }
    }

    /// Route left-mouse-down clicks inside the detail column to pane focus.
    /// WKWebView eats mouse events entirely, so the SwiftUI
    /// `.simultaneousGesture(TapGesture())` on `paneCell` never fires when
    /// the user clicks the chat input or any webview surface. A local
    /// NSEvent monitor intercepts the event before AppKit dispatch: we
    /// look at the click's window-space x, subtract sidebar width, and
    /// pick which pane owns that x range. It has a second job: a click in a
    /// pane body is a deliberate act on that pane, so it stamps interaction
    /// on the MacroPad controller — see the comment at that call for why the
    /// stamp is NOT tied to the focus change. Pass the event through
    /// unchanged so WKWebView still receives it — except presses in a pane
    /// header, which are CONSUMED because neither SwiftUI nor AppKit's title-bar
    /// handling acts on them there (see `PaneHeaderStrip`'s doc): the close X,
    /// rename on a lower-band double-click, the window drag, and the title-bar
    /// double-click action.
    private func installPaneFocusClickMonitor() {
        guard paneFocusClickMonitor == nil else { return }
        paneFocusClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            // The `!isEmpty` guard this paragraph is about now lives in
            // `paneHit(for:)`, shared with the right-click monitor. It is
            // `!isEmpty` and not `count > 1` because a double-click on a pane
            // header renames its session, and a single pane is the common case
            // for that. That is LOAD-BEARING rather than merely harmless — the
            // branch below also acknowledges an unread mark, which matters
            // most with one pane. (It used to be argued that the branch was
            // inert at one pane, because `focusedPaneIndex` is clamped to 0
            // wherever the strip shrinks; that was true only while the branch
            // did nothing but move focus. The clamp is still an invariant held
            // in `SessionStore` rather than a check here, and is still what
            // makes the focus CALL a no-op.) The cost the widening carried:
            // the sidebar measurement and the full `PaneLayoutMetrics`
            // computation run on every left mouse-down in the single-pane
            // case, the common one — and, since the extraction, on every right
            // mouse-down anywhere in the detail column too.
            guard let (store, hit) = Self.paneHit(for: event) else { return event }
            let index = hit.index
            let paneW = hit.paneWidth
            let localPoint = hit.local
            let clickYFromTop = localPoint.y

            // Close controls first (chevron, then X): they live in the pane header, which macOS 26
            // covers with the detail column's scroll-edge BackdropView
            // (see PaneHeaderStrip's doc for what that band was and was
            // not measured to do). Hit-test it here instead and consume
            // the event so the click can't also start a window drag on
            // the way out.
            //
            // Two limitations OF THAT KIND, accepted rather than
            // guarded. This is not the whole inventory: the rect's
            // geometric preconditions are listed on
            // `closeButtonHitRect`, and where one breaks, a consumed
            // click can land on blank header space or on the window's
            // own traffic lights. A round of review asked for a bare-modifier
            // test and an app-active test; the modifier test read
            // `deviceIndependentFlagsMask`, which contains `.capsLock`
            // — so an engaged Caps Lock killed the button outright,
            // the reported bug back in a narrower form. Its sibling
            // could not be shown to do anything: by the time a local
            // monitor sees the mouse-down, `NSApp.isActive` is already
            // true, so it cannot tell an activating click from any
            // other. What remains, unguarded and deliberately so:
            //   - ctrl-click and Cmd+click close the pane rather than
            //     meaning secondary-click / "new pane".
            //   - the click that brings a background window forward
            //     closes a pane instead of only activating, which a
            //     real control's default `acceptsFirstMouse == false`
            //     would have swallowed. `closePane` keeps the session,
            //     so the cost is re-opening a pane, not losing work.
            // Fixing either needs a measurement first, not a guess:
            // the guesses cost a round and shipped a worse bug. The
            // measurement for the second one is cheap — `isKeyWindow`
            // is set inside `NSWindow.sendEvent`, which this monitor
            // precedes, so logging it here for a click that raises a
            // background window would say whether it discriminates.
            //
            // `paneShowsCloseButton` is what `PaneHeaderStrip`'s
            // `showCloseButton` reads: hit-testing an X that is not drawn
            // would close a pane from blank header space.
            // The close-options chevron overlaps the X's right slop, so it is
            // tested first. Anchored under the chevron's own rect, in screen
            // coordinates for `popUp(... in: nil)`.
            let menuRect = PaneHeaderStrip.closeMenuHitRect(paneWidth: paneW)
            if store.paneShowsCloseButton(at: index), menuRect.contains(localPoint), let window = event.window {
                let contentHeight = window.contentView?.bounds.height ?? window.frame.height
                let anchorInWindow = CGPoint(x: event.locationInWindow.x - localPoint.x + menuRect.minX,
                                             y: contentHeight - menuRect.maxY)
                if index != store.focusedPaneIndex {
                    store.setFocusedPaneIndex(index)
                }
                if PaneHeaderMenu.showCloseOptions(store: store, paneIndex: index,
                                                   at: window.convertPoint(toScreen: anchorInWindow)) {
                    return nil
                }
            }
            if store.paneShowsCloseButton(at: index),
               PaneHeaderStrip.closeButtonHitRect(paneWidth: paneW).contains(localPoint) {
                // notice, not debug: this is the only record that the
                // geometry-derived branch removed a pane, and debug
                // does not survive to a log capture. Same rule the
                // background-reconcile subsystem follows.
                logger.notice("""
                    [pane] close X hit: index=\(index, privacy: .public) \
                    paneW=\(paneW, privacy: .public) \
                    sidebar=\(hit.sidebarWidth, privacy: .public) \
                    local=(\(localPoint.x, privacy: .public),\
                    \(localPoint.y, privacy: .public))
                    """)
                store.closePane(at: index)
                return nil
            }
            // Double-click the header to rename, for the same
            // reason the close X is hit-tested here rather than by
            // SwiftUI: no mouse event reaches what that strip draws.
            // Consumed ONLY when a sheet actually opened.
            // Ordered after the close X so the X keeps the smaller,
            // more specific target.
            // Only the header's lower band: the title-bar band's
            // double-click is the title-bar action (below), and the
            // window's top resize edge (which reaches here with a
            // NEGATIVE y) snaps that edge to the screen top.
            let titleBarHeight: CGFloat = 28
            if event.clickCount == 2,
               clickYFromTop > titleBarHeight, clickYFromTop < PaneHeaderStrip.height,
               store.beginRenameForPane(at: index) {
                return nil
            }
            // Skip the title bar so window-drag clicks don't move
            // focus. Since the stamp below moved inside this branch,
            // the band now also gates ACKNOWLEDGEMENT: a click in a
            // pane's top 28pt acknowledges nothing. Hoisting the stamp
            // above the test would fix that and would also make
            // dragging the window by a pane's header clear that pane's
            // mark, which is not an act on the pane — left as it is
            // deliberately, not by omission.
            // Deliberately applied AFTER the close-X test and
            // not as an early return: the X's target spans y 8…40 and
            // this band is y <= 28, so an early return would kill the
            // top 20 of its 32pt — an intermittent failure that only
            // works when clicked low, which is worse to diagnose than
            // a dead button.
            if clickYFromTop > titleBarHeight {
                // Focus only moves when it isn't already here, but the
                // MacroPad stamp is unconditional — and the difference
                // is the whole point. Clearing an unread mark needs a
                // deliberate act on that pane AFTER its turn finished
                // (see `MacroPadUnreadTracker.markSeq`), and clicking
                // the pane you are already in is exactly that act. Tying
                // the stamp to the focus CHANGE would mean the one pane
                // most likely to be lit — the one you left focused when
                // you walked away — is the one clicking cannot
                // acknowledge, which is how this was found.
                if index != store.focusedPaneIndex {
                    store.setFocusedPaneIndex(index)
                }
                self?.macroPad?.noteInteraction(paneIndex: index)
            }
            // Dragging the header moves the window. Nothing else in the
            // header handles a press, so the event is consumed: the drag
            // tracks to mouse-up, and passing the stale mouse-down on
            // afterwards would hand SwiftUI a press with no release.
            // Consuming also skips `NSWindow.sendEvent`, which is what makes a
            // clicked background window key, so do that here.
            if event.clickCount == 1,
               Self.headerPressIsUnhandledChrome(event, yFromTop: clickYFromTop),
               let window = event.window {
                // Cmd-drag moves a background window without raising it.
                if !window.isKeyWindow, !event.modifierFlags.contains(.command) {
                    window.makeKeyAndOrderFront(nil)
                }
                window.performDrag(with: event)
                return nil
            }
            // The title-bar double-click, which AppKit does not perform here
            // for the same reason it does not drag. Title-bar band only: the
            // lower band belongs to rename.
            if event.clickCount == 2, clickYFromTop <= titleBarHeight,
               Self.headerPressIsUnhandledChrome(event, yFromTop: clickYFromTop),
               let window = event.window {
                Self.performTitleBarDoubleClick(on: window)
                return nil
            }
            return event
        }
        // `addLocalMonitorForEvents` returns nil on sandboxing/mask rejection
        // (see the NSEvent monitor coverage matrix in CLAUDE.md). There is no
        // retry — not because the `guard` above forbids one (on failure the
        // property is left nil, so a second call WOULD re-install) but
        // because there is exactly one call site, in
        // `applicationDidFinishLaunching`. Its
        // sibling `installKeyTypingMonitor` has warned about this for a
        // while; this one now has more to lose — a nil here silently takes
        // out pane focus by click, the close X, header rename, header window drag and double-click, AND one of the
        // two mouse gestures that acknowledge an unread mark on an
        // already-focused pane. The other three routes survive it: typing,
        // the pad key, and a click on that session's sidebar row, which
        // reaches the controller through SwiftUI rather than this monitor.
        if paneFocusClickMonitor == nil {
            logger.warning("installPaneFocusClickMonitor: addLocalMonitorForEvents returned nil — pane focus by click, the close X, header rename, header window drag and double-click, and acknowledging a MacroPad unread mark by clicking its pane are all dead (typing, the pad key, and clicking its sidebar row still acknowledge)")
        }
    }

    /// Route a right-click on a pane header to `PaneHeaderMenu`.
    ///
    /// A separate monitor rather than a branch in the left-click one because
    /// the two match different event masks; everything they share — which pane
    /// the point is in, and where inside it — is `paneHit(for:)`.
    ///
    /// It exists at all for the reason the close X is hit-tested by a monitor:
    /// macOS 26 covers the header band with the detail column's scroll-edge
    /// `BackdropView`, so a SwiftUI `.contextMenu` on `PaneHeaderStrip` would
    /// never open. See that type's doc for what was and was not measured.
    ///
    /// The event is consumed only when a menu actually opened, mirroring the
    /// double-click-to-rename rule: a right-click that showed nothing should
    /// still reach whatever would otherwise have handled it.
    private func installPaneHeaderContextMenuMonitor() {
        guard paneHeaderContextMenuMonitor == nil else { return }
        paneHeaderContextMenuMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { event in
            guard let (store, hit) = Self.paneHit(for: event) else { return event }
            // The whole 48pt strip, including the top 28pt the left monitor
            // skips. That band is skipped there so a click that starts a
            // window drag does not also move focus; a right-click starts no
            // drag, so the exclusion has nothing to protect here.
            guard hit.local.y < PaneHeaderStrip.height else { return event }
            // Screen coordinates: `PaneHeaderMenu.show` pops with a nil view,
            // and the window is the only thing that can do the conversion.
            guard let window = event.window else { return event }
            let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
            // Right-clicking a pane is an act on that pane, exactly as
            // left-clicking one is — move focus before the menu opens so the
            // verbs act on the pane the user is looking at, and so `Rename…`
            // and the sidebar highlight agree with it.
            if hit.index != store.focusedPaneIndex {
                store.setFocusedPaneIndex(hit.index)
            }
            guard PaneHeaderMenu.show(store: store, paneIndex: hit.index, at: screenPoint) else {
                return event
            }
            return nil
        }
        if paneHeaderContextMenuMonitor == nil {
            logger.warning("installPaneHeaderContextMenuMonitor: addLocalMonitorForEvents returned nil — right-clicking a pane header opens nothing (the session's sidebar row still carries the same menu)")
        }
    }

    /// Local `.keyDown` monitor that stamps interaction — "the user is here,
    /// working in this pane" — onto the MacroPad controller. It feeds two of
    /// `MacroPadUnreadTracker`'s clearing questions, both through
    /// `stampInteraction`: *which* session the user is with, and — since the
    /// generation rule — *when*, because a keystroke is an act that can
    /// acknowledge a mark recorded before it. It says nothing about the other
    /// two: whether a human is at the machine at all (presence, computed
    /// separately in `MacroPadController.refresh()` from `CGEventSource` and
    /// the pad's own press timestamp) or whether that human is looking at
    /// Canopy (app activation, mirrored from `NSApp.isActive` by
    /// `MacroPadController.observeActivation()`). It cannot stand in for
    /// activation either, despite being a local monitor that (as a
    /// consequence of AppKit local-monitor delivery) only ever fires while
    /// Canopy is frontmost: it fires on a keystroke, not on the transition of
    /// becoming frontmost, so returning to Canopy by any means that isn't
    /// itself a keystroke into a pane — Cmd+Tab and then just looking, a
    /// click on the Dock icon — produces no event here at all. What
    /// `observeActivation()` closes is NOT "the mark clears on return":
    /// returning bumps no generation, so bare Cmd+Tab clears nothing by
    /// design. It closes the case where an act ALREADY happened while
    /// `isAppActive` was still false — a pad press, or the click that
    /// activates Canopy — and the activation has to land for that act to
    /// count.
    ///
    /// Does not care about the key's content — any keystroke into a Canopy
    /// window is the signal — but it does not literally see every key.
    /// `cmdWMonitor` is installed FIRST and returns `nil` (consuming the
    /// event) for a plain Cmd+W with a key window present; a local monitor
    /// that returns `nil` measurably stops every later-registered local
    /// monitor for the same event type from seeing that event at all —
    /// verified with a standalone two-monitor harness dispatched through
    /// `NSApp.sendEvent(_:)` (not tested against the real app, and
    /// `sendEvent(_:)` is only one of the paths an event can take to a local
    /// monitor). So a plain Cmd+W is the one keystroke this monitor never
    /// observes — narrow, since closing a session isn't "still typing in
    /// it", but worth stating precisely rather than the unconditional claim
    /// this doc used to make. Unlike `cmdWMonitor`, this monitor only
    /// observes: it MUST return the event unmodified, or every other keyDown
    /// consumer in the app (menu shortcuts, the webview's own input) stops
    /// receiving keys. Not probe-reachable — it needs a live `NSApplication`
    /// event loop, which the DEBUG probe does not run.
    private func installKeyTypingMonitor() {
        guard keyTypingMonitor == nil else { return }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let window = event.window, isCanopyWindow(window),
                  let store = SessionStore.shared, !store.panes.isEmpty
            else { return event }
            self?.macroPad?.noteInteraction(paneIndex: store.focusedPaneIndex)
            return event
        }
        // `addLocalMonitorForEvents` returns nil on sandboxing/mask
        // rejection (see the NSEvent monitor coverage matrix in CLAUDE.md) —
        // a silent nil here would mean typing quietly stops ACKNOWLEDGING
        // MacroPad unread marks forever, since `guard keyTypingMonitor == nil`
        // above never retries once this method has run once. Not presence:
        // `CGEventSource` sees every keystroke whether or not this monitor
        // exists, so presence is the one thing a nil here cannot break.
        guard let monitor else {
            logger.warning("installKeyTypingMonitor: addLocalMonitorForEvents returned nil — keystrokes will never acknowledge a MacroPad unread mark (presence, the pad key and mouse clicks are unaffected)")
            return
        }
        keyTypingMonitor = monitor
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Read the peer names while the CLIs are still up. This is the LAST
        // point at which they exist: each CLI deletes its
        // `~/.claude/sessions/<pid>.json` on exit, and a `/rename` is an
        // in-place write that fires no directory event, so a rename inside the
        // final poll interval is only ever seen here. `ShimProcess.stop`
        // carries the same call for the close-one-session path, but quit does
        // not route live sessions through it — renaming and then quitting is
        // the headline case, and it was open until this line existed.
        PeerNameStore.shared.captureNow()

        // Same shape as the line above, and the same reason it is here rather
        // than in `stop()`: quit does not route a live owned shim through
        // that path, so a prompt the phone was told `ok` about would vanish
        // with no trace at all. Nothing can be delivered at this point — what
        // this leaves behind is the count in the log.
        ShimProcess.discardAllQueuedPhoneReplies()

        // Saving the layout and normalizing the saved frame to one pane's
        // width are mutually exclusive — but the deciding question is
        // "will the next launch rebuild the pane strip?", NOT "did the user
        // click Save". A capture with no session pane restores to nothing
        // (see `SessionRestoreSnapshot.isEmpty`), so it has to take the
        // normalize branch too or the user gets a multi-pane-wide window
        // with a single giant pane in it.
        if Self.shouldSaveRestoreSnapshot {
            let snapshot = SessionStore.shared?.captureRestoreSnapshot()
            if let snapshot, !snapshot.isEmpty {
                SessionStorePersistence.saveRestoreSnapshot(snapshot)
            } else {
                // Reached when the store is gone (the `shared` weak ref is
                // nil) or the strip held no session pane. The first is not
                // supposed to happen and is the reason this logs: the user
                // asked to save and is getting a discard, which is otherwise
                // indistinguishable from having clicked Quit.
                if snapshot == nil {
                    logger.error("Save-and-Quit requested but SessionStore.shared is nil — layout NOT saved")
                }
                normalizeSavedFrameForSinglePane()
                SessionStorePersistence.clearRestoreSnapshot()
            }
        } else {
            normalizeSavedFrameForSinglePane()
            SessionStorePersistence.clearRestoreSnapshot()
        }
        // Quit, and only our own files — see `WebViewContainer.purgeOwnEntryFiles`.
        WebViewContainer.purgeOwnEntryFiles()
        macroPad?.shutdown()
        rosterPublisher?.stop()
        remoteRosterWatcher?.stop()
        if let monitor = cmdWMonitor {
            NSEvent.removeMonitor(monitor)
            cmdWMonitor = nil
        }
        if let paneFocusClickMonitor {
            NSEvent.removeMonitor(paneFocusClickMonitor)
            self.paneFocusClickMonitor = nil
        }
        if let paneHeaderContextMenuMonitor {
            NSEvent.removeMonitor(paneHeaderContextMenuMonitor)
            self.paneHeaderContextMenuMonitor = nil
        }
        if let keyTypingMonitor {
            NSEvent.removeMonitor(keyTypingMonitor)
            self.keyTypingMonitor = nil
        }
    }

    /// Runs only on the discard-layout quit path. On Save-and-Quit the full
    /// multi-pane width is deliberately kept because the panes come back.
    /// Quitting with 2+ panes otherwise leaves the multi-pane window width
    /// in the saved frame, so the next session would open as one giant pane
    /// spanning the whole multi-pane-wide window. Rewrite the saved width
    /// to sidebar + the focused pane's current visual width, i.e. the
    /// window the user would get by closing the other panes before quit.
    private func normalizeSavedFrameForSinglePane() {
        guard let store = SessionStore.shared,
              store.panes.count > 1,
              let window = NSApp.windows.first(where: { isCanopyWindow($0) })
        else { return }
        let sidebar = PaneWindowSizer.measuredSidebarWidthTrustingCollapse(in: window)
        let detailW = max(0, window.frame.width - sidebar)
        let widths = PaneLayoutMetrics.paneWidths(
            detailWidth: detailW,
            weights: store.panes.map(\.preferredWidth),
            dividerWidth: SessionStore.paneDividerWidth,
            minimumWidth: SessionStore.paneMinDragWidth
        )
        let focusedW = widths.indices.contains(store.focusedPaneIndex)
            ? widths[store.focusedPaneIndex]
            : (widths.first ?? SessionStore.paneDefaultWidth)
        var frame = window.frame
        frame.size.width = sidebar + focusedW
        logger.info("normalizeSavedFrameForSinglePane: \(Int(window.frame.width)) → \(Int(frame.size.width)) (sidebar=\(Int(sidebar)) focusedPane=\(Int(focusedW)))")
        saveWindowFrame(frame)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        logger.info("applicationShouldHandleReopen: hasVisibleWindows=\(flag)")
        // Sidebar shell: single window. Bring the existing main window forward,
        // or let the system create a fresh one if it was actually closed.
        if let main = NSApp.windows.first(where: { isAppWindow($0) }) {
            main.makeKeyAndOrderFront(nil)
            return false
        }
        return true
    }

    /// Set by the quit prompt, read by `applicationWillTerminate`, and it
    /// decides between two mutually exclusive quit-time writes (snapshot vs.
    /// single-pane frame normalization).
    @MainActor
    private static var shouldSaveRestoreSnapshot = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Sweep up shims orphaned by mid-flight reconnects so they don't trigger
        // the "session still running" prompt below — they have no UI anyway.
        ShimProcess.stopOrphanedSessions()

        if ShimProcess.hasActiveSession {
            let count = ShimProcess.activeCount
            let alert = NSAlert()
            alert.messageText = "Active Sessions Running"
            alert.informativeText = "\(count) session\(count == 1 ? " is" : "s are") still running. Quitting will stop all sessions.\n\nSave and Quit restores this pane layout and your open sessions next launch."
            alert.addButton(withTitle: "Save and Quit")
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            // AppKit assigns Escape by BUTTON TITLE, not by position: the one
            // titled "Cancel" gets it wherever it sits, and measuring this
            // alert on macOS 26.6 shows all three lines below already match
            // what AppKit picked. They are pinned anyway so that renaming or
            // localizing "Cancel" cannot silently move Escape onto the
            // destructive discard — with a third button titled anything else,
            // Escape ends up bound to nothing.
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[1].keyEquivalent = ""
            alert.buttons[2].keyEquivalent = "\u{1b}"
            alert.alertStyle = .warning
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                Self.shouldSaveRestoreSnapshot = true
            case .alertSecondButtonReturn:
                Self.shouldSaveRestoreSnapshot = false
            default:
                Self.shouldSaveRestoreSnapshot = false
                return .terminateCancel
            }
        } else if SessionStore.shared?.hasPanedSessionOutlivingQuit == true {
            // Daemon and mirror sessions outlive this quit: nothing stops, and the layout is always worth keeping.
            Self.shouldSaveRestoreSnapshot = true
        }
        // No active sessions and no paned daemon or mirror session → no alert, shouldSaveRestoreSnapshot stays false.
        // That used to mean "nothing to restore" and no longer quite does: a
        // `.dormant` session is an open row with no shim, so a store holding
        // only those reaches here with rows worth saving and gets none of them
        // saved. What gates it is `closeSession`'s promotion, and the
        // condition is narrower than it looks: it fires only when the closed
        // session WAS the selection (`else if case .session(let sel) =
        // selection, sel == id`), which in the ordinary single-strip case it
        // is — so closing paned sessions one by one keeps waking the next
        // dormant row, and this state is not reached at all. Two strip shapes
        // defeat it. A surviving launcher pane: `panes` never empties, so the
        // branch that promotes is never taken. And an ALREADY-empty strip:
        // `closePane` left `selection == .launcher`, so the closed session is
        // not the selection and nothing is promoted. Either way, closing the
        // last shim-backed session leaves dormant rows and no shim. A restore
        // itself cannot produce it, because `SessionRestoreSnapshot.isEmpty` still requires
        // a surviving session pane and so guarantees at least one shim at
        // launch. Accepted, not overlooked — those rows did not survive a
        // relaunch at all before the open block became restorable, and
        // widening this gate means an alert that says "N sessions are still
        // running" when none are.
        //
        // A neighbouring case is NOT gated here and is worth knowing about:
        // with a shim still running but no SESSION pane left in the strip
        // (Cmd+N over the last one, or closing it while a launcher pane
        // stays), the prompt DOES fire, and `applicationWillTerminate` then
        // discards the capture because `SessionRestoreSnapshot.isEmpty` is
        // pane-based. The outcome matches what the user got before this
        // feature — nothing comes back — but the capture now carries real
        // sessions on the way to the bin, and that branch logs nothing.

        Self.isTerminating = true
        return .terminateNow
    }

    private func isAppWindow(_ window: NSWindow) -> Bool {
        isCanopyWindow(window)
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().delegate = ForegroundNotificationPresenter.shared
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                logger.error("Notification permission error: \(error.localizedDescription)")
            }
        }
    }

    @objc private func handleCloseButton(_ sender: NSButton) {
        guard let window = sender.window else {
            logger.warning("handleCloseButton: sender has no window reference")
            return
        }
        // The Cmd+W path is intercepted by `cmdWMonitor` before AppKit dispatches
        // `performClose(_:)`, so this only fires for real mouse clicks on the
        // red title-bar button — always window-only, never session-close.
        logger.debug("handleCloseButton: red close button clicked")
        windowCloseOnly(window)
    }

    /// Install or reinstall the close-interception delegate proxy on a window.
    private func installDelegateProxy(for window: NSWindow) {
        let windowId = ObjectIdentifier(window)
        // Already installed and still active
        if let existing = delegateProxies[windowId], window.delegate === existing { return }

        let proxy = WindowDelegateProxy()
        proxy.originalDelegate = window.delegate
        window.delegate = proxy
        delegateProxies[windowId] = proxy
    }

    @objc private func windowDidBecomeMain(_ note: Notification) {
        guard let window = note.object as? NSWindow,
              isAppWindow(window)
        else { return }
        configureCanopyWindow(window)
    }

    /// Installs the close proxy / overrides the close button / restores
    /// the saved frame and registers the resize+move+close observers.
    /// Idempotent: only the per-window-instance bits run once.
    private func configureCanopyWindow(_ window: NSWindow) {
        // Install close interception (reinstall if SwiftUI reset the delegate)
        installDelegateProxy(for: window)

        // Override close button target/action (deferred so SwiftUI finishes its setup first).
        // This is the primary close-protection mechanism.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let closeButton = window.standardWindowButton(.closeButton) {
                closeButton.target = self
                closeButton.action = #selector(self.handleCloseButton(_:))
            }
        }

        // First-time window configuration: restore the saved frame
        // ourselves (overriding SwiftUI's defaultSize / per-instance
        // autosave) and start tracking resizes so the frame survives a
        // window destroy-recreate cycle.
        guard !configuredWindows.contains(window) else { return }
        configuredWindows.add(window)

        let savedAutosave = window.frameAutosaveName
        logger.debug("configureCanopyWindow: id=\(window.identifier?.rawValue ?? "nil", privacy: .public) autosave=\(savedAutosave, privacy: .public) frame=\(NSStringFromRect(window.frame), privacy: .public)")

        if let saved = readSavedWindowFrame(forScreen: window.screen) {
            // SwiftUI applies `defaultSize` synchronously during window
            // creation, then runs view updates on this RunLoop pass. A
            // single `setFrame` call here would race against any
            // late-arriving SwiftUI restore, so we apply twice: once now,
            // once one runloop later. Both calls are no-ops if the user
            // has already started resizing.
            logger.debug("  restoring saved frame: \(NSStringFromRect(saved), privacy: .public)")
            window.setFrame(saved, display: true)
            DispatchQueue.main.async {
                window.setFrame(saved, display: true)
            }
        } else {
            logger.debug("  no saved frame yet — leaving SwiftUI defaultSize")
        }

        let resizeToken = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window, queue: .main
        ) { [weak self] note in
            guard let self, let w = note.object as? NSWindow else { return }
            self.saveWindowFrame(w.frame)
        }

        let moveToken = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window, queue: .main
        ) { [weak self] note in
            guard let self, let w = note.object as? NSWindow else { return }
            self.saveWindowFrame(w.frame)
        }

        var closeToken: NSObjectProtocol?
        closeToken = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window, queue: .main
        ) { [weak self] _ in
            NotificationCenter.default.removeObserver(resizeToken)
            NotificationCenter.default.removeObserver(moveToken)
            if let closeToken {
                NotificationCenter.default.removeObserver(closeToken)
            }
            if let self {
                self.delegateProxies.removeValue(forKey: ObjectIdentifier(window))
            }
        }
    }

    private func saveWindowFrame(_ frame: NSRect) {
        // Skip below-minimum sizes so a transient zero/tiny frame during
        // teardown doesn't get persisted and then silently rejected by
        // `readSavedWindowFrame`'s `>= 600 / >= 400` clamp on next launch.
        guard frame.size.width >= minRestoredSize.width,
              frame.size.height >= minRestoredSize.height
        else { return }
        let dict: [String: Double] = [
            "x": frame.origin.x,
            "y": frame.origin.y,
            "w": frame.size.width,
            "h": frame.size.height,
        ]
        UserDefaults.standard.set(dict, forKey: savedFrameKey)
        logger.debug("saveWindowFrame: \(NSStringFromRect(frame), privacy: .public)")
    }

    /// Read the saved frame and clamp it onto the given screen so a
    /// window saved on a now-disconnected display doesn't materialize
    /// off-screen. Size is shrunk first if it exceeds the screen, then
    /// origin is clamped — otherwise `visible.maxX - rect.width` would
    /// go negative for oversized rects and the origin clamp would push
    /// the window off the left edge.
    private func readSavedWindowFrame(forScreen screen: NSScreen?) -> NSRect? {
        guard let dict = UserDefaults.standard.dictionary(forKey: savedFrameKey),
              let x = dict["x"] as? Double,
              let y = dict["y"] as? Double,
              let w = dict["w"] as? Double,
              let h = dict["h"] as? Double,
              w >= 600, h >= 400
        else { return nil }
        var rect = NSRect(x: x, y: y, width: w, height: h)
        if let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let clampedW = min(rect.width, visible.width)
            let clampedH = min(rect.height, visible.height)
            rect.size = NSSize(width: clampedW, height: clampedH)
            rect.origin.x = min(max(rect.origin.x, visible.minX), visible.maxX - clampedW)
            rect.origin.y = min(max(rect.origin.y, visible.minY), visible.maxY - clampedH)
        }
        return rect
    }
}

/// Resizes the main window to fit the current pane layout, applying the
/// "grow on add / shrink on close" contract from the spec. Falls back to
/// equal-share across all panes when the desired width exceeds the current
/// screen.
enum PaneWindowSizer {
    /// Matches the ideal from navigationSplitViewColumnWidth(min:220, ideal:280, max:360)
    /// in CanopyApp.swift's NavigationSplitView; the fallback branch tolerates
    /// drift at min/max ranges.
    static let assumedSidebarWidth: CGFloat = 280

    @MainActor
    static func applyForCurrentPanes(store: SessionStore) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && isCanopyWindow($0) })
                          ?? NSApp.windows.first(where: { isCanopyWindow($0) }),
              let screen = window.screen ?? NSScreen.main else {
            logger.info("PaneWindowSizer: no Canopy window found; skipping resize")
            return
        }
        // Empty panes → leave the window alone. Resizing to sidebar-only
        // would collapse the frame while closeSession is still settling
        // selection onto the next open session / launcher.
        guard !store.panes.isEmpty else {
            logger.info("[Pane] Sizer: panes empty; skipping resize")
            return
        }

        let sidebar = measuredSidebarWidthTrustingCollapse(in: window)
        let dividers = CGFloat(max(0, store.panes.count - 1)) * SessionStore.paneDividerWidth
        let sumPaneW = store.panes.reduce(0) { $0 + $1.preferredWidth }
        let target = sidebar + sumPaneW + dividers
        let screenMax = screen.visibleFrame.width
        let currentW = window.frame.width

        let paneWidths = store.panes.map { Int($0.preferredWidth) }
        logger.info("[Pane] Sizer.apply: panes=\(paneWidths) sidebar=\(Int(sidebar)) sumPaneW=\(Int(sumPaneW)) dividers=\(Int(dividers)) target=\(Int(target)) screenMax=\(Int(screenMax)) currentWindowW=\(Int(currentW))")

        var newFrame = window.frame
        if target <= screenMax {
            newFrame.size.width = target
            logger.info("[Pane] Sizer: target fits (\(Int(target))<=\(Int(screenMax))); setting window width to target")
        } else {
            // Fallback: cap at screen and equal-share the detail column.
            let detailBudget = max(0, screenMax - sidebar - dividers)
            let share = detailBudget / CGFloat(store.panes.count)
            logger.warning("[Pane] Sizer FALLBACK: target=\(Int(target))>screenMax=\(Int(screenMax)); equal-share each pane to \(Int(share))pt")
            for i in store.panes.indices {
                store.forceSetPaneWidth(at: i, to: share)
            }
            newFrame.size.width = screenMax
        }

        // Clamp origin.x so the wider window doesn't shoot off-screen.
        if newFrame.maxX > screen.visibleFrame.maxX {
            newFrame.origin.x = max(screen.visibleFrame.minX, screen.visibleFrame.maxX - newFrame.width)
        }

        // Non-animated: setFrame(_:display:) grows/shrinks the window in
        // a single frame. Animation caused the embedded WKWebView's
        // scroll position to drift while intermediate frames sized the
        // web content column mid-flight.
        logger.info("[Pane] Sizer: resizing window \(Int(currentW)) → \(Int(newFrame.size.width))")
        window.setFrame(newFrame, display: true)
    }

    /// The single sidebar-width measurement shared by ALL consumers — the
    /// sizer (`applyForCurrentPanes`), the click monitor's hit-testing,
    /// quit-time frame normalization, and
    /// `SessionStore.normalizePaneWeightsToVisualWidths`. Trusts a collapsed
    /// sidebar as 0 — treating it as 280 would shift pane
    /// hit-tests right by the phantom sidebar (click pane N → focus pane
    /// N−1, Cmd+W closes the wrong pane) or inflate the sizer's window
    /// target by 280 pt per pane operation. The `split.frame.width > 0`
    /// guard covers the startup false positive (split view not yet laid
    /// out reads as zero-width — sizing from that once caused a window
    /// grow/shrink loop back when a didResize observer fed pane state;
    /// that observer is gone, but the guard stays cheap and correct).
    /// All consumers MUST share one measurement: an earlier iteration
    /// where the sizer distrusted a collapsed sidebar (assumed 280) while
    /// weight normalization trusted it made every pane add/close drift
    /// the window ~280 pt wider whenever the sidebar was collapsed.
    ///
    /// Collapse is read from `isHidden` / `isSubviewCollapsed`, not the frame:
    /// a collapsed sidebar keeps its last width (measured, macOS 27).
    @MainActor
    static func measuredSidebarWidthTrustingCollapse(in window: NSWindow) -> CGFloat {
        guard let split = findSplitView(in: window), split.frame.width > 0,
              let sidebar = split.arrangedSubviews.first
        else { return assumedSidebarWidth }
        if sidebar.isHidden || split.isSubviewCollapsed(sidebar) { return 0 }
        return sidebar.frame.width
    }

    /// NavigationSplitView is backed by an NSSplitView on macOS; BFS the
    /// content view for it.
    @MainActor
    private static func findSplitView(in window: NSWindow) -> NSSplitView? {
        guard let root = window.contentView else { return nil }
        var queue: [NSView] = [root]
        while let view = queue.first {
            queue.removeFirst()
            if let split = view as? NSSplitView { return split }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}
