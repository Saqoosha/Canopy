import Foundation

/// Answers the CC webview's `@terminal:<name>` mention from the session's
/// terminal drawer.
///
/// On send, the page asks the host for each mentioned terminal with
/// `get_terminal_contents` and attaches the answer as a `<terminal>` block. The
/// extension looks the name up in `vscode.window.terminals`, which the shim
/// leaves empty, so a pane answers the request itself with the drawer's text.
/// A session has one drawer, so every name gets it. With no shell running the
/// answer is `null`, as the extension answers a name it does not find, and the
/// page attaches nothing.
enum TerminalMention {
    static let requestKind = "get_terminal_contents"
    /// The extension keeps the last 100 lines and marks the cut the same way.
    static let maxLines = 100
    /// Screen rows read for `maxLines` lines: wrapped rows join into one line,
    /// so reading only `maxLines + 1` rows could hide that output was cut.
    static let rowsToRead = maxLines * 4
    static let cutMarker = "[earlier output cut]"

    /// The id of a `get_terminal_contents` request, or nil.
    static func requestId(_ dict: [String: Any]) -> String? {
        guard dict["type"] as? String == "request",
              let requestId = dict["requestId"] as? String,
              (dict["request"] as? [String: Any])?["type"] as? String == requestKind else { return nil }
        return requestId
    }

    /// The frame that answers `dict` here, or nil when `dict` is not a
    /// `get_terminal_contents` request or no `contents` provider is set and the
    /// request should go on to the session.
    static func localAnswer(_ dict: [String: Any], contents: (() -> String?)?) -> [String: Any]? {
        guard let contents, let requestId = requestId(dict) else { return nil }
        return response(requestId: requestId, contents: contents())
    }

    /// `text` split at any line break, with trailing spaces and blank lines at
    /// the end dropped, cut to the last `maxLines` lines.
    static func contents(fromScreen text: String) -> String {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            String(line.reversed().drop { $0 == " " }.reversed())
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard lines.count > maxLines else { return lines.joined(separator: "\n") }
        return ([cutMarker] + lines.suffix(maxLines)).joined(separator: "\n")
    }

    /// What the drawer's mention button puts in the composer: `@terminal:`
    /// and the shell's name. The leading space is load-bearing. The page reads
    /// text starting with `@` as a file path and quotes it
    /// (`@"terminal:fish"`), which the send-time `@terminal:` match then misses;
    /// other text is inserted unquoted, and not again while the composer holds it.
    static func mentionText(shellPath: String) -> String {
        let name = (shellPath as NSString).lastPathComponent.filter { !$0.isWhitespace }
        return " @terminal:" + (name.isEmpty ? "shell" : name)
    }

    /// The shell the drawer runs, as Ghostty picks it: `$SHELL`, else the
    /// passwd entry. Only a label: every name gets the drawer.
    static var loginShellPath: String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty { return shell }
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return "" }
        return String(cString: shell)
    }

    /// The host request that inserts `text` at the composer's caret, as the
    /// extension sends it for an editor selection.
    static func insertFrame(text: String) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "request", "channelId": "", "requestId": "",
                     "request": ["type": "insert_at_mention", "text": text]] as [String: Any]]
    }

    /// The frame that answers request `requestId`, as the extension would.
    static func response(requestId: String, contents: String?) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "response", "requestId": requestId,
                     "response": ["type": requestKind + "_response",
                                  "content": contents.map { $0 as Any } ?? NSNull()] as [String: Any]] as [String: Any]]
    }
}
