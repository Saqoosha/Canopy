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

    var isOpen = false
    var height: CGFloat = SessionTerminal.defaultHeight
    /// The shell's title (OSC 0/2), shown in the drawer's header.
    var title: String?
    /// Set when libghostty would not start a surface; the drawer says so
    /// instead of showing a blank box.
    private(set) var startFailed = false
    /// Set by `toggle()` when opening, so the view takes the keyboard once it
    /// is actually in a window. Consumed by `TerminalHost.makeNSView`.
    @ObservationIgnored private var focusOnNextMount = false

    @ObservationIgnored private(set) var view: GhosttyTerminalView?

    nonisolated init() {}

    func toggle() {
        isOpen.toggle()
        focusOnNextMount = isOpen
    }

    func consumeFocusOnMount() -> Bool {
        defer { focusOnNextMount = false }
        return focusOnNextMount
    }

    /// The terminal view, starting the shell on first use.
    func ensureView(workingDirectory: URL) -> GhosttyTerminalView? {
        if let view { return view }
        let view = GhosttyTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: height))
        view.onTitleChange = { [weak self] in self?.title = $0 }
        // `exit` in the shell closes the drawer; the next open starts a new shell.
        view.onProcessExit = { [weak self] in self?.close() }
        guard view.createSurface(workingDirectory: workingDirectory.path) else {
            startFailed = true
            return nil
        }
        startFailed = false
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

/// The drawer under a session's webview: a drag handle, a one-line header,
/// and the terminal.
struct TerminalDrawer: View {
    let terminal: SessionTerminal
    let workingDirectory: URL
    @State private var dragStartHeight: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            header
            if terminal.startFailed {
                Text("The terminal could not start.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
            } else {
                TerminalHost(terminal: terminal, workingDirectory: workingDirectory)
            }
        }
        .frame(height: terminal.height)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal")
            Text(terminal.title ?? workingDirectory.path.replacingOccurrences(
                of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                terminal.toggle()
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
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStartHeight ?? terminal.height
                    dragStartHeight = start
                    terminal.height = max(SessionTerminal.minHeight, start - value.translation.height)
                }
                .onEnded { _ in dragStartHeight = nil }
        )
        .onHover { inside in
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
    }
}

/// Hosts the session's long-lived `GhosttyTerminalView`. Mounting reparents it
/// into a fresh container; dismantling only detaches it, so the shell keeps
/// running while another session is in the pane.
private struct TerminalHost: NSViewRepresentable {
    let terminal: SessionTerminal
    let workingDirectory: URL

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        if let view = terminal.ensureView(workingDirectory: workingDirectory) {
            view.removeFromSuperview()
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
            // Not focused here: the container is not in a window yet.
            view.focusWhenAttached = terminal.consumeFocusOnMount()
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {}

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }
}
