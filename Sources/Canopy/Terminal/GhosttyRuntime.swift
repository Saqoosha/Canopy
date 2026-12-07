import AppKit
import os.log
@preconcurrency import GhosttyKit
import GhosttyKitResources

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "GhosttyRuntime")

/// The one `ghostty_app_t` the GUI process owns, created the first time a
/// terminal drawer opens. Every `GhosttyTerminalView` is a surface of it.
///
/// Ported from Sessylph's `GhosttyApp`, with the clipboard callbacks rewritten
/// for the Ghostty 1.4 C API (MIME-typed reads and writes, explicit deny).
/// Never touched by the daemon: it has no NSApplication and opens no drawer.
@MainActor
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t?
    private var initFailed = false

    private init() {}

    /// Creates the app on first use. Returns nil, and stays nil for the life
    /// of the process, if libghostty refused to start.
    func ensureApp() -> ghostty_app_t? {
        if let app { return app }
        guard !initFailed else { return nil }
        initFailed = true

        // terminfo (`xterm-ghostty`) and shell integration resolve through
        // this. Set before ghostty_init so the core reads it at startup.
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
        // Actions arrive from ghostty_app_tick, which runs on main (wakeup_cb
        // hops there); Sessylph shipped on the same assumption.
        runtime.action_cb = { _, target, action in
            MainActor.assumeIsolated {
                GhosttyRuntime.shared.handleAction(target: target, action: action)
            }
        }
        runtime.read_clipboard_cb = { userdata, location, state, mimes, mimesLen, _ in
            GhosttyRuntime.readClipboard(userdata, location: location, state: state, mimes: mimes, mimesLen: mimesLen)
        }
        // OSC 52 reads that policy says need confirmation: Canopy has no
        // prompt for them, so they are refused.
        runtime.confirm_read_clipboard_cb = { userdata, _, state, _ in
            guard let surface = GhosttyRuntime.view(fromSurfaceUserdata: userdata)?.surface else { return }
            ghostty_surface_deny_clipboard_request(surface, state)
        }
        runtime.write_clipboard_cb = { _, location, content, len, confirm in
            // Writes that need confirmation (OSC 52 from a program) are dropped
            // for the same reason; copy from a selection never asks.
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

    /// Canopy's terminal settings. The user's own Ghostty config is NOT loaded:
    /// the drawer matches Canopy's light palette whatever Ghostty is set to.
    private static func makeConfig() -> ghostty_config_t? {
        guard let config = ghostty_config_new() else {
            logger.error("ghostty_config_new returned nil")
            return nil
        }
        let lines = [
            "font-size = 12",
            // CoreText otherwise falls back to a Chinese serif for kana and kanji.
            "font-codepoint-map = U+3000-U+30FF,U+4E00-U+9FFF,U+F900-U+FAFF,U+FF00-U+FFEF=Hiragino Sans",
            "theme = GitHub Light",
            "background = #ffffff",
            "foreground = #1f2328",
            "scrollback-limit = 10000000",
            "window-padding-x = 8",
            "window-padding-y = 4",
            "confirm-close-surface = false",
            "copy-on-select = false",
            "mouse-scroll-multiplier = 1",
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
        return config
    }

    // MARK: - Callbacks

    /// libghostty does not document which thread runs the clipboard and close
    /// callbacks, so anything touching AppKit state goes through here.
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
    /// reads as unavailable. Synchronous because the result says whether the
    /// read started; NSPasteboard reads are safe off main.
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
        guard wantsText, let text = NSPasteboard.general.string(forType: .string) else {
            return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
        }
        let bytes = Array(text.utf8)
        "text/plain".withCString { mime in
            bytes.withUnsafeBufferPointer { buf in
                buf.withMemoryRebound(to: CChar.self) { cbuf in
                    var content = ghostty_clipboard_content_s(mime: mime, data: cbuf.baseAddress, len: cbuf.count)
                    withUnsafePointer(to: &content) { contentPtr in
                        var complete = ghostty_clipboard_complete_s(
                            contents: contentPtr, contents_len: 1,
                            available: nil, available_len: 0,
                            confirmed: false, remember: false)
                        ghostty_surface_complete_clipboard_request(surface, &complete, state)
                    }
                }
            }
        }
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }

    private func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            guard let view = view(from: target), let ptr = action.action.set_title.title else { return false }
            view.onTitleChange?(String(cString: ptr))
            return true
        case GHOSTTY_ACTION_PWD:
            guard let view = view(from: target), let ptr = action.action.pwd.pwd else { return false }
            view.onPwdChange?(String(cString: ptr))
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            let open = action.action.open_url
            guard let ptr = open.url, open.len > 0 else { return false }
            let str = String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(open.len)), as: UTF8.self)
            guard let url = URL(string: str), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return false }
            NSWorkspace.shared.open(url)
            return true
        case GHOSTTY_ACTION_CLOSE_WINDOW, GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            guard let view = view(from: target) else { return false }
            view.onProcessExit?()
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
