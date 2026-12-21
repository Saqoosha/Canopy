import Foundation

struct TodoItem: Equatable {
    /// The CLI's own word: `pending`, `in_progress`, `completed`.
    let status: String
    let text: String
}

/// Where the session is in its todo list, for the sidebar row.
struct TodoProgress: Equatable {
    let done: Int
    let total: Int
    /// The step in progress, when there is one.
    let current: String?

    var label: String { "\(done)/\(total)" }

    var wire: [String: Any] {
        var dict: [String: Any] = ["done": done, "total": total]
        if let current { dict["current"] = current }
        return dict
    }

    init(done: Int, total: Int, current: String?) {
        self.done = done
        self.total = total
        self.current = current
    }

    init?(wire: Any?) {
        guard let dict = wire as? [String: Any], let done = dict["done"] as? Int,
              let total = dict["total"] as? Int, done >= 0, done < total else { return nil }
        self.init(done: done, total: total, current: dict["current"] as? String)
    }

    /// Nil for a list with nothing left to do.
    init?(items: [TodoItem]) {
        let done = items.filter { $0.status == "completed" }.count
        guard done < items.count else { return nil }
        self.init(done: done, total: items.count,
                  current: items.first { $0.status == "in_progress" }.map { String($0.text.prefix(120)) })
    }
}

/// The session's current todo list, read off the main conversation's frames.
/// The one judge of whether a list still stands: `TodoCardScript` and the
/// sidebar row both show what it holds.
struct TodoTracker: Equatable {
    /// Empty unless something is left to do.
    private(set) var items: [TodoItem] = []
    /// A list was written live or a replay was read, so another replay adds nothing.
    private(set) var isSettled = false
    private var prompted = false
    /// Claude replied; a local command such as `/compact` ends without it.
    private var answered = false
    private var wroteList = false
    private var failed = false
    private var stopped = false

    var progress: TodoProgress? { TodoProgress(items: items) }

    /// The page's message; `TodoCardScript` takes it before the extension does.
    func frame(working: Bool) -> [String: Any] {
        ["type": "from-extension", "message": [
            "type": "canopy_todo", "working": working,
            "items": items.map { ["status": $0.status, "text": $0.text] },
        ] as [String: Any]]
    }

    mutating func observe(_ ioMsg: [String: Any]) {
        guard !(ioMsg["parent_tool_use_id"] is String) else { return }
        switch ioMsg["type"] as? String {
        case "assistant":
            // The last frame decides: the CLI retries past an earlier error.
            failed = ioMsg["error"] is String
            if (ioMsg["message"] as? [String: Any])?["model"] as? String != "<synthetic>" { answered = true }
            guard let list = Self.writtenList(ioMsg) else { return }
            (isSettled, wroteList) = (true, true)
            items = TodoProgress(items: list) == nil ? [] : list
        case "user":
            if Self.text(ioMsg).hasPrefix("[Request interrupted") { stopped = true }
            if Self.isFromUser(ioMsg) { prompted = true }
        default:
            break
        }
    }

    /// A turn the user started and Claude answered without a list means Claude has moved on
    /// from the old one. One that failed or was stopped says nothing.
    mutating func endTurn(failed resultFailed: Bool) {
        if prompted, answered, !wroteList, !failed, !stopped, !resultFailed { items = [] }
        (prompted, answered, wroteList, failed, stopped) = (false, false, false, false, false)
    }

    /// Rebuilds the list from a replayed conversation, which has no `result`:
    /// a turn ends where the user's next one starts. `isQueuedCommand` marks a
    /// prompt that joined the turn already running.
    static func replaying(_ messages: [[String: Any]], working: Bool) -> TodoTracker {
        var tracker = TodoTracker()
        for message in messages {
            if message["type"] as? String == "user", !(message["parent_tool_use_id"] is String), isFromUser(message),
               message["isQueuedCommand"] as? Bool != true {
                tracker.endTurn(failed: false)
            }
            tracker.observe(message)
        }
        if !working { tracker.endTurn(failed: false) }
        tracker.isSettled = true
        return tracker
    }

    private static func writtenList(_ ioMsg: [String: Any]) -> [TodoItem]? {
        guard let content = (ioMsg["message"] as? [String: Any])?["content"] as? [[String: Any]],
              let call = content.last(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "TodoWrite" }),
              let todos = (call["input"] as? [String: Any])?["todos"] as? [[String: Any]]
        else { return nil }
        return todos.map { TodoItem(status: $0["status"] as? String ?? "pending", text: $0["content"] as? String ?? "") }
    }

    /// `UserRecordKind.prompt`, plus the two it leaves out that a person also
    /// sends: a slash command and an image with no text.
    private static func isFromUser(_ ioMsg: [String: Any]) -> Bool {
        guard ioMsg["isSynthetic"] as? Bool != true, ioMsg["isMeta"] as? Bool != true else { return false }
        if case .prompt = ClaudeSessionHistory.classifyUserRecord(ioMsg) { return true }
        if text(ioMsg).hasPrefix("<command-") { return true }
        let blocks = (ioMsg["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return blocks.contains { $0["type"] as? String == "image" }
    }

    private static func text(_ ioMsg: [String: Any]) -> String {
        let content = (ioMsg["message"] as? [String: Any])?["content"]
        if let string = content as? String { return string }
        return (content as? [[String: Any]])?.lazy.compactMap { $0["text"] as? String }.first ?? ""
    }
}
