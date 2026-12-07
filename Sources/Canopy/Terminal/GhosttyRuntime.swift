import AppKit
import os.log
@preconcurrency import GhosttyKit
import GhosttyKitResources

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "GhosttyRuntime")

/// The one `ghostty_app_t` the GUI process owns, created the first time a
/// terminal drawer opens. Every `GhosttyTerminalView` is a surface of it.
/// Never touched by the daemon: it has no NSApplication and opens no drawer.
@MainActor
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t?
    private var initFailed = false

    private init() {}

    /// Creates the app on first use. Returns nil, and stays nil for the life
    /// of the process, after any failure.
    func ensureApp() -> ghostty_app_t? {
        if let app { return app }
        guard !initFailed else {
            logger.error("libghostty failed to start earlier in this process; no terminal")
            return nil
        }
        initFailed = true

        // Resources (terminfo, shell integration, themes) resolve through this;
        // set before ghostty_init.
        setenv("GHOSTTY_RESOURCES_DIR", GhosttyKitResources.directoryURL.appendingPathComponent("ghostty").path, 1)

        let result = ghostty_init(0, nil)
        guard result == GHOSTTY_SUCCESS else {
            logger.error("ghostty_init failed with code \(result)")
            return nil
        }
        guard let config = Self.makeConfig() else { return nil }
        defer { ghostty_config_free(config) }

        var runtime = ghostty_runtime_config_s()
        runtime.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtime.supports_selection_clipboard = false
        runtime.wakeup_cb = { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { GhosttyRuntime.shared.tick() }
            }
        }
        // Actions only run on main: from the app tick and from surface calls.
        runtime.action_cb = { _, target, action in
            MainActor.assumeIsolated {
                GhosttyRuntime.shared.handleAction(target: target, action: action)
            }
        }
        runtime.read_clipboard_cb = { userdata, location, state, mimes, mimesLen, _ in
            GhosttyRuntime.readClipboard(userdata, location: location, state: state, mimes: mimes, mimesLen: mimesLen)
        }
        // A paste Ghostty finds unsafe (newlines without bracketed paste) is
        // asked about; every other read that needs confirmation is refused.
        runtime.confirm_read_clipboard_cb = { userdata, confirm, state, request in
            guard let view = GhosttyRuntime.view(fromSurfaceUserdata: userdata), let surface = view.surface else { return }
            guard request == GHOSTTY_CLIPBOARD_REQUEST_PASTE,
                  let text = confirm.flatMap({ GhosttyRuntime.plainText(in: $0.pointee) }) else {
                ghostty_surface_deny_clipboard_request(surface, state)
                return
            }
            nonisolated(unsafe) let unsafeView = view
            nonisolated(unsafe) let unsafeState = state
            DispatchQueue.main.async {
                MainActor.assumeIsolated { GhosttyRuntime.askToPaste(text, into: unsafeView, state: unsafeState) }
            }
        }
        runtime.write_clipboard_cb = { _, location, content, len, confirm in
            guard !confirm, location == GHOSTTY_CLIPBOARD_STANDARD, let content, len > 0 else { return }
            var text: String?
            for i in 0..<len {
                let item = content[i]
                guard let mime = item.mime, String(cString: mime) == "text/plain", let data = item.data else { continue }
                text = String(decoding: UnsafeRawBufferPointer(start: data, count: item.len), as: UTF8.self)
                break
            }
            guard let text else { return }
            GhosttyRuntime.onMain {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        runtime.close_surface_cb = { userdata, _ in
            guard let view = GhosttyRuntime.view(fromSurfaceUserdata: userdata) else { return }
            nonisolated(unsafe) let unsafeView = view
            GhosttyRuntime.onMain { unsafeView.onProcessExit?() }
        }

        app = ghostty_app_new(&runtime, config)
        guard app != nil else {
            logger.error("ghostty_app_new returned nil")
            return nil
        }
        initFailed = false
        logger.notice("libghostty started")
        return app
    }

    func tick() {
        guard let app else { return }
        ghostty_app_tick(app)
    }

    // MARK: - Config

    /// Canopy's terminal settings. The user's own Ghostty config is not loaded.
    private static func makeConfig() -> ghostty_config_t? {
        guard let config = ghostty_config_new() else {
            logger.error("ghostty_config_new returned nil")
            return nil
        }
        let lines = [
            "font-size = 12",
            // CoreText otherwise falls back to a Chinese serif for kana and kanji.
            "font-codepoint-map = U+3000-U+30FF,U+4E00-U+9FFF,U+F900-U+FAFF,U+FF00-U+FFEF=Hiragino Sans",
            "theme = GitHub Light Default",
            "background = #ffffff",
            "foreground = #1f2328",
            "scrollback-limit = 10000000",
            "window-padding-x = 8",
            "window-padding-y = 4",
            "confirm-close-surface = false",
            "copy-on-select = false",
            "mouse-scroll-multiplier = 1",
            // Programs never read the clipboard (OSC 52). Their writes need
            // confirmation, and write_clipboard_cb drops those.
            "clipboard-read = deny",
            "clipboard-write = ask",
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-ghostty-\(getpid())", isDirectory: true)
        let file = dir.appendingPathComponent("config")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Failed to write ghostty config: \(error.localizedDescription, privacy: .public)")
            ghostty_config_free(config)
            return nil
        }
        defer { try? FileManager.default.removeItem(at: dir) }
        ghostty_config_load_file(config, file.path)
        ghostty_config_finalize(config)
        for i in 0..<ghostty_config_diagnostics_count(config) {
            let diagnostic = ghostty_config_get_diagnostic(config, i)
            logger.error("ghostty config: \(diagnostic.message.map { String(cString: $0) } ?? "?", privacy: .public)")
        }
        return config
    }

    // MARK: - Callbacks

    /// libghostty does not document which thread runs the write and close callbacks.
    nonisolated private static func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }

    nonisolated static func view(fromSurfaceUserdata userdata: UnsafeMutableRawPointer?) -> GhosttyTerminalView? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttyTerminalView>.fromOpaque(userdata).takeUnretainedValue()
    }

    private func view(from target: ghostty_target_s) -> GhosttyTerminalView? {
        guard target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface else { return nil }
        return Self.view(fromSurfaceUserdata: ghostty_surface_userdata(surface))
    }

    /// Serves `text/plain` from the general pasteboard; every other MIME type
    /// reads as unavailable.
    nonisolated private static func readClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?,
        mimes: UnsafePointer<UnsafePointer<CChar>?>?,
        mimesLen: Int
    ) -> ghostty_clipboard_read_result_e {
        guard location == GHOSTTY_CLIPBOARD_STANDARD,
              let surface = view(fromSurfaceUserdata: userdata)?.surface else {
            return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
        }
        let wantsText = (0..<mimesLen).contains { i in
            mimes?[i].map { String(cString: $0) == "text/plain" } ?? false
        }
        guard wantsText, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
        }
        complete(surface, text: text, state: state, confirmed: false)
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }

    /// Completes a read with `text` as its only `text/plain` representation.
    nonisolated private static func complete(
        _ surface: ghostty_surface_t, text: String, state: UnsafeMutableRawPointer?, confirmed: Bool
    ) {
        let bytes = Array(text.utf8)
        "text/plain".withCString { mime in
            bytes.withUnsafeBufferPointer { buf in
                buf.withMemoryRebound(to: CChar.self) { cbuf in
                    var content = ghostty_clipboard_content_s(mime: mime, data: cbuf.baseAddress, len: cbuf.count)
                    withUnsafePointer(to: &content) { contentPtr in
                        var request = ghostty_clipboard_complete_s(
                            contents: contentPtr, contents_len: 1,
                            available: nil, available_len: 0,
                            confirmed: confirmed, remember: false)
                        ghostty_surface_complete_clipboard_request(surface, &request, state)
                    }
                }
            }
        }
    }

    /// The `text/plain` representation of a confirmation, copied out of
    /// memory that is only valid during the callback.
    nonisolated private static func plainText(in confirm: ghostty_clipboard_confirm_s) -> String? {
        guard let contents = confirm.contents else { return nil }
        for i in 0..<confirm.contents_len {
            let item = contents[i]
            guard let mime = item.mime, String(cString: mime) == "text/plain", let data = item.data, item.len > 0 else { continue }
            return String(decoding: UnsafeRawBufferPointer(start: data, count: item.len), as: UTF8.self)
        }
        return nil
    }

    /// Asks before a multi-line paste; the answer completes or denies the
    /// pending read. Nothing is answered if the surface ended meanwhile.
    private static func askToPaste(_ text: String, into view: GhosttyTerminalView, state: UnsafeMutableRawPointer?) {
        let alert = NSAlert()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        alert.messageText = "Paste \(lines) lines into the terminal?"
        alert.informativeText = String(text.prefix(400))
        alert.addButton(withTitle: "Paste")
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak view] response in
            guard let surface = view?.surface else { return }
            if response == .alertFirstButtonReturn {
                complete(surface, text: text, state: state, confirmed: true)
            } else {
                ghostty_surface_deny_clipboard_request(surface, state)
            }
        }
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    /// A link a terminal program asked to open: web links only, since any
    /// other scheme makes macOS ask which app should handle it.
    nonisolated static func openableURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            guard let view = view(from: target), let ptr = action.action.set_title.title else { return false }
            view.onTitleChange?(String(cString: ptr))
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            let open = action.action.open_url
            guard let ptr = open.url, open.len > 0 else { return false }
            let str = String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(open.len)), as: UTF8.self)
            guard let url = Self.openableURL(str) else { return false }
            NSWorkspace.shared.open(url)
            return true
        case GHOSTTY_ACTION_SCROLLBAR:
            guard let view = view(from: target) else { return false }
            let bar = action.action.scrollbar
            view.updateScrollbar(total: bar.total, offset: bar.offset, len: bar.len)
            return true
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            switch action.action.mouse_shape {
            case GHOSTTY_MOUSE_SHAPE_TEXT: NSCursor.iBeam.set()
            case GHOSTTY_MOUSE_SHAPE_POINTER: NSCursor.pointingHand.set()
            default: NSCursor.arrow.set()
            }
            return true
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            return true
        case GHOSTTY_ACTION_RING_BELL:
            NSSound.beep()
            return true
        default:
            return false
        }
    }
}
