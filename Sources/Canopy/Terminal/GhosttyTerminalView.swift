import AppKit
import os.log
@preconcurrency import GhosttyKit

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "GhosttyTerminalView")

/// One libghostty surface: a Metal-rendered terminal running the user's login
/// shell. The owner, `SessionTerminal`, keeps the view across SwiftUI remounts
/// and only reparents it.
@MainActor
final class GhosttyTerminalView: NSView, @preconcurrency NSTextInputClient {
    var onTitleChange: ((String) -> Void)?
    var onProcessExit: (() -> Void)?
    /// Take the keyboard the next time this view lands in a window.
    var focusWhenAttached = false

    nonisolated(unsafe) private(set) var surface: ghostty_surface_t?
    private var markedText = NSMutableAttributedString()
    private var trackingArea: NSTrackingArea?
    /// Text from insertText() during interpretKeyEvents, consumed by keyDown.
    private var keyTextAccumulator: [String] = []
    private var interpretingKeys = false

    private let scrollThumb = NSView()
    private var scrollHideTimer: Timer?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        scrollThumb.wantsLayer = true
        scrollThumb.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.5).cgColor
        scrollThumb.layer?.cornerRadius = 4
        scrollThumb.alphaValue = 0
        addSubview(scrollThumb)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let surface { ghostty_surface_free(surface) }
    }

    // MARK: - Surface lifecycle

    private var scale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private var displayID: UInt32? {
        (window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Starts the login shell in `workingDirectory`. False if libghostty could
    /// not start or refused the surface.
    @discardableResult
    func createSurface(workingDirectory: String) -> Bool {
        guard surface == nil else { return true }
        guard let app = GhosttyRuntime.shared.ensureApp() else { return false }

        var config = ghostty_surface_config_new()
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(self).toOpaque()))
        config.scale_factor = Double(scale)
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
        // command nil = the user's login shell.
        workingDirectory.withCString { wd in
            config.working_directory = wd
            surface = ghostty_surface_new(app, &config)
        }
        guard let surface else {
            logger.error("ghostty_surface_new returned nil")
            return false
        }
        syncSurfaceGeometry()
        updateTrackingAreas()
        return true
    }

    func teardown() {
        if let surface {
            ghostty_surface_free(surface)
            self.surface = nil
        }
    }

    private func syncSurfaceGeometry() {
        guard let surface else { return }
        if let displayID { ghostty_surface_set_display_id(surface, displayID) }
        let s = scale
        ghostty_surface_set_content_scale(surface, Double(s), Double(s))
        ghostty_surface_set_size(surface, UInt32(max(bounds.width, 1) * s), UInt32(max(bounds.height, 1) * s))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncSurfaceGeometry()
        if let surface { ghostty_surface_set_occlusion(surface, window != nil) }
        if focusWhenAttached, let window {
            focusWhenAttached = false
            window.makeFirstResponder(self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncSurfaceGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncSurfaceGeometry()
    }

    // MARK: - Focus

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let surface { ghostty_surface_set_focus(surface, true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let surface { ghostty_surface_set_focus(surface, false) }
        return ok
    }

    // MARK: - Edit menu

    private func perform(_ action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    /// Through the binding action so bracketed paste and the clipboard
    /// callbacks apply, as in Ghostty itself.
    @objc func paste(_ sender: Any?) { _ = perform("paste_from_clipboard") }
    @objc func copy(_ sender: Any?) { _ = perform("copy_to_clipboard") }
    override func selectAll(_ sender: Any?) { _ = perform("select_all") }

    // MARK: - Keyboard

    /// Key events go to ghostty_surface_key in keyDown, not selector dispatch;
    /// super would beep on deleteBackward: and friends.
    override func doCommand(by selector: Selector) {}

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        let hadMarkedText = hasMarkedText()
        keyTextAccumulator = []
        interpretingKeys = true
        interpretKeyEvents([event])
        interpretingKeys = false

        // The IME handled the key: send what it committed (it may also have
        // started composing the next character), not the key itself.
        if hadMarkedText || hasMarkedText() {
            sendCommittedText(keyTextAccumulator.joined())
            return
        }

        var key = keyEvent(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS)
        let text = keyTextAccumulator.joined()
        if text.isEmpty {
            ghostty_surface_key(surface, key)
        } else {
            text.withCString { ptr in
                key.text = ptr
                ghostty_surface_key(surface, key)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        guard let surface else { return }
        ghostty_surface_key(surface, keyEvent(event, action: GHOSTTY_ACTION_RELEASE))
    }

    override func flagsChanged(with event: NSEvent) {
        guard let surface else { return }
        let mod: UInt32
        switch event.keyCode {
        case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        let mods = Self.mods(event.modifierFlags)
        let pressed = mods.rawValue & mod != 0
        ghostty_surface_key(surface, keyEvent(event, action: pressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE))
    }

    /// IME output goes in as typed text (a key event with no key), as in
    /// Ghostty itself; `ghostty_surface_text` would make it a paste.
    private func sendCommittedText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        var key = ghostty_input_key_s()
        key.action = GHOSTTY_ACTION_PRESS
        key.keycode = 0
        key.mods = ghostty_input_mods_e(GHOSTTY_MODS_NONE.rawValue)
        key.consumed_mods = ghostty_input_mods_e(GHOSTTY_MODS_NONE.rawValue)
        text.withCString { ptr in
            key.text = ptr
            ghostty_surface_key(surface, key)
        }
    }

    /// The shell has exited and the surface only shows Ghostty's exit message.
    var processExited: Bool {
        guard let surface else { return true }
        return ghostty_surface_process_exited(surface)
    }

    /// Up to `maxRows` rows of the primary screen ending at the cursor row, as
    /// plain text; nil with no surface or when libghostty would not read them.
    func recentText(maxRows: UInt32) -> String? {
        guard let surface else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_history(surface, GHOSTTY_TEXT_FORMAT_PLAIN, maxRows, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let bytes = text.text else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: UnsafeRawPointer(bytes), count: Int(text.text_len)),
                      as: UTF8.self)
    }

    private func keyEvent(_ event: NSEvent, action: ghostty_input_action_e) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(event.keyCode)
        key.mods = Self.mods(event.modifierFlags)
        key.consumed_mods = ghostty_input_mods_e(GHOSTTY_MODS_NONE.rawValue)
        key.text = nil
        return key
    }

    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(mods)
    }

    // MARK: - Mouse

    private func mouseButton(_ event: NSEvent, _ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e) {
        guard let surface else { return }
        ghostty_surface_mouse_button(surface, state, button, Self.mods(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT)
    }
    override func mouseUp(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT) }
    override func rightMouseDown(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT) }
    override func rightMouseUp(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT) }
    override func otherMouseDown(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE) }
    override func otherMouseUp(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE) }

    override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }
        let pos = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, pos.x, bounds.height - pos.y, Self.mods(event.modifierFlags))
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas { x *= 2; y *= 2 }
        var mods: Int32 = event.hasPreciseScrollingDeltas ? 1 : 0
        let momentum: Int32
        switch event.momentumPhase {
        case .began: momentum = 1
        case .stationary: momentum = 2
        case .changed: momentum = 3
        case .ended: momentum = 4
        case .cancelled: momentum = 5
        case .mayBegin: momentum = 6
        default: momentum = 0
        }
        mods |= momentum << 1
        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    // MARK: - NSTextInputClient (IME)

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let surface else { return }
        markedText.mutableString.setString("")
        ghostty_surface_preedit(surface, nil, 0)
        let text: String
        if let s = string as? NSAttributedString {
            text = s.string
        } else if let s = string as? String {
            text = s
        } else {
            return
        }
        // A commit outside keyDown (an IME candidate clicked, the Character
        // Viewer) has no key event to carry it.
        if interpretingKeys {
            keyTextAccumulator.append(text)
        } else {
            sendCommittedText(text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let surface else { return }
        if let s = string as? NSAttributedString {
            markedText = NSMutableAttributedString(attributedString: s)
        } else if let s = string as? String {
            markedText = NSMutableAttributedString(string: s)
        }
        let text = markedText.string
        ghostty_surface_preedit(surface, text, UInt(text.utf8.count))
    }

    func unmarkText() {
        markedText.mutableString.setString("")
        if let surface { ghostty_surface_preedit(surface, nil, 0) }
    }

    func hasMarkedText() -> Bool { markedText.length > 0 }
    func markedRange() -> NSRange { markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange() }
    func selectedRange() -> NSRange { NSRange() }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return .zero }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let viewPoint = NSPoint(x: x, y: bounds.height - y)
        guard let window else { return NSRect(origin: viewPoint, size: NSSize(width: w, height: h)) }
        let screenPoint = window.convertPoint(toScreen: convert(viewPoint, to: nil))
        return NSRect(origin: screenPoint, size: NSSize(width: w, height: h))
    }

    // MARK: - Scrollbar

    func updateScrollbar(total: UInt64, offset: UInt64, len: UInt64) {
        guard total > 0, len > 0, len < total else {
            scrollHideTimer?.invalidate()
            scrollThumb.alphaValue = 0
            return
        }
        let inset: CGFloat = 2, width: CGFloat = 8
        let track = bounds.height - inset * 2
        let thumb = max(CGFloat(len) / CGFloat(total) * track, 24)
        let maxOffset = CGFloat(total - len)
        let fraction = maxOffset > 0 ? CGFloat(offset) / maxOffset : 0
        scrollThumb.frame = NSRect(x: bounds.width - width - inset,
                                   y: inset + (track - thumb) * (1 - fraction),
                                   width: width, height: thumb)
        scrollThumb.alphaValue = 1
        scrollHideTimer?.invalidate()
        scrollHideTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.3
                    self.scrollThumb.animator().alphaValue = 0
                }
            }
        }
    }

    // MARK: - Drag and drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let surface,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty,
              // Typed in as a paste: a newline or control byte in a name could run a command.
              !urls.contains(where: { $0.path.unicodeScalars.contains { $0.properties.generalCategory == .control } })
        else { return false }
        let text = urls.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
        return true
    }
}
