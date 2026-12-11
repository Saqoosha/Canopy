import AppKit
import Observation
import SwiftUI

/// The terminal drawer of one `OpenSession`: whether it is open, its height,
/// and the `GhosttyTerminalView` whose shell outlives the drawer being hidden
/// or the pane switching to another session.
///
/// The shell runs in the GUI process, not in canopyd, so it ends when Canopy
/// quits. It starts in the session's folder and is only offered where that
/// folder is on this Mac (`Origin.localWorkingDirectory`).
@MainActor
@Observable
final class SessionTerminal {
    static let defaultHeight: CGFloat = 240
    static let minHeight: CGFloat = 80

    private(set) var isOpen = false
    var height: CGFloat = SessionTerminal.defaultHeight
    /// The shell's title (OSC 0/2), shown in the drawer's header.
    var title: String?
    /// Set when libghostty would not start a surface; the drawer says so
    /// instead of showing a blank box.
    private(set) var startFailed = false

    @ObservationIgnored private(set) var view: GhosttyTerminalView?

    nonisolated init() {}

    /// Ctrl+`, ignoring Caps Lock and key repeat.
    nonisolated static func isToggleChord(modifiers: NSEvent.ModifierFlags, characters: String?, isRepeat: Bool) -> Bool {
        !isRepeat
            && modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .control
            && characters == "`"
    }

    /// Opens the drawer, starting a shell in `workingDirectory` if none is
    /// running, with the keyboard in it; or hides it.
    func toggle(workingDirectory: URL) {
        if isOpen {
            hide()
            return
        }
        isOpen = true
        startFailed = false
        // A shell that exited at once leaves Ghostty's message and no close.
        if view?.processExited == true { close(); isOpen = true }
        guard let view = ensureView(workingDirectory: workingDirectory) else {
            startFailed = true
            return
        }
        // Not focused now: the drawer mounts on the next SwiftUI pass.
        view.focusWhenAttached = true
    }

    /// What an `@terminal:` mention attaches (`TerminalMention`), or nil when
    /// no shell is running. A hidden drawer's shell still counts.
    func mentionContents() -> String? {
        let rows = UInt32(TerminalMention.rowsToRead)
        guard let view, !view.processExited, let text = view.recentText(maxRows: rows) else { return nil }
        // One more row reads differently only when history goes on above the limit.
        let earlierRowsExist = view.recentText(maxRows: rows + 1).map { $0 != text } ?? false
        return TerminalMention.contents(fromScreen: text, earlierRowsExist: earlierRowsExist)
    }

    /// Hides the drawer; the shell keeps running.
    func hide() {
        isOpen = false
        view?.focusWhenAttached = false
    }

    private func ensureView(workingDirectory: URL) -> GhosttyTerminalView? {
        if let view { return view }
        let view = GhosttyTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: height))
        view.onTitleChange = { [weak self] in self?.title = $0 }
        // `exit` in the shell closes the drawer; the next open starts a new
        // shell. Deferred so the surface is not freed inside libghostty's own
        // callback, and checked so a late exit cannot close a newer shell.
        view.onProcessExit = { [weak self, weak view] in
            DispatchQueue.main.async {
                guard let self, let view, self.view === view else { return }
                let hadKeyboard = view.window?.firstResponder === view
                self.close()
                if hadKeyboard { SessionStore.shared?.returnKeyboardToFocusedPane() }
            }
        }
        guard view.createSurface(workingDirectory: workingDirectory.path) else { return nil }
        self.view = view
        return view
    }

    /// Ends the shell and hides the drawer.
    func close() {
        isOpen = false
        title = nil
        guard let view else { return }
        self.view = nil
        view.removeFromSuperview()
        view.teardown()
    }
}

/// The drawer under a session's webview: a one-line header that drags to
/// resize, and the terminal.
struct TerminalDrawer: View {
    let terminal: SessionTerminal
    let workingDirectory: URL
    /// The tallest the drawer may be, so the chat above keeps some room.
    let maxHeight: CGFloat
    /// Puts an `@terminal:` mention in the session's composer.
    let onMention: () -> Void
    @State private var dragStartHeight: CGFloat?

    private var shownHeight: CGFloat {
        min(terminal.height, max(SessionTerminal.minHeight, maxHeight))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if terminal.startFailed {
                Text("The terminal could not start.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
            } else {
                TerminalHost(terminal: terminal)
            }
        }
        .frame(height: shownHeight)
    }

    private var header: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                Text(terminal.title ?? workingDirectory.path.replacingOccurrences(
                    of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: .top))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartHeight ?? shownHeight
                        dragStartHeight = start
                        terminal.height = max(SessionTerminal.minHeight, start - value.translation.height)
                    }
                    .onEnded { _ in dragStartHeight = nil }
            )
            Button(action: onMention) {
                Image(systemName: "at")
            }
            .buttonStyle(.borderless)
            .help("Mention this terminal in the message")
            Button {
                terminal.hide()
                SessionStore.shared?.returnKeyboardToFocusedPane()
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .help("Hide Terminal (⌃`)")
            Button {
                terminal.close()
                SessionStore.shared?.returnKeyboardToFocusedPane()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("End the shell and close the terminal")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }
}

/// Hosts the session's long-lived `GhosttyTerminalView`. Mounting reparents it
/// into a fresh container; dismantling only detaches it, so the shell keeps
/// running while another session is in the pane.
private struct TerminalHost: NSViewRepresentable {
    let terminal: SessionTerminal

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        if let view = terminal.view {
            view.removeFromSuperview()
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {}

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }
}
