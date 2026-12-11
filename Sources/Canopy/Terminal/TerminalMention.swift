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
    static let cutMarker = "[earlier output cut]"

    /// The id of a `get_terminal_contents` request, or nil.
    static func requestId(_ dict: [String: Any]) -> String? {
        guard dict["type"] as? String == "request",
              let requestId = dict["requestId"] as? String,
              (dict["request"] as? [String: Any])?["type"] as? String == requestKind else { return nil }
        return requestId
    }

    /// The screen rows read up to the cursor, with trailing spaces and blank
    /// rows at the end dropped, cut to the last `maxLines` lines.
    static func contents(fromScreen text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(line.reversed().drop { $0 == " " || $0 == "\r" }.reversed())
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard lines.count > maxLines else { return lines.joined(separator: "\n") }
        return ([cutMarker] + lines.suffix(maxLines)).joined(separator: "\n")
    }

    /// What the drawer's mention button puts in the composer: `@terminal:`
    /// and the shell's name. The leading space is load-bearing. The page reads
    /// text starting with `@` as a file path and quotes it
    /// (`@"terminal:fish"`), which the send-time `@terminal:` match then misses;
    /// any other text is inserted as is.
    static func mentionText(shellPath: String) -> String {
        let name = (shellPath as NSString).lastPathComponent.filter { !$0.isWhitespace }
        return " @terminal:" + (name.isEmpty ? "shell" : name)
    }

    /// The user's login shell, the one the drawer runs.
    static var loginShellPath: String {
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
