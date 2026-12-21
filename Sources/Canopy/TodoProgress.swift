import Foundation

/// Where the session is in its todo list, for the sidebar row. Read off the
/// `TodoWrite` calls on the wire; `TodoCardScript` draws the list itself.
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
              let total = dict["total"] as? Int, total > 0 else { return nil }
        self.init(done: done, total: total, current: dict["current"] as? String)
    }

    /// Nil for a list with nothing left to do.
    init?(todos: [[String: Any]]) {
        let done = todos.filter { $0["status"] as? String == "completed" }.count
        guard done < todos.count else { return nil }
        self.init(done: done, total: todos.count,
                  current: todos.first { $0["status"] as? String == "in_progress" }?["content"] as? String)
    }

    /// The last `TodoWrite` in a main-conversation `assistant` frame. The outer
    /// nil means the frame has none; `.some(nil)` means the list is finished.
    static func update(from ioMsg: [String: Any]) -> TodoProgress?? {
        guard ioMsg["type"] as? String == "assistant", !(ioMsg["parent_tool_use_id"] is String),
              let message = ioMsg["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]],
              let call = content.last(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "TodoWrite" }),
              let todos = (call["input"] as? [String: Any])?["todos"] as? [[String: Any]]
        else { return .none }
        return .some(TodoProgress(todos: todos))
    }

    /// What is left of `todo` when a turn ends. A turn the user started that
    /// wrote no list means Claude has moved on from the old one.
    static func afterTurn(_ todo: TodoProgress?, prompted: Bool, wroteList: Bool) -> TodoProgress? {
        prompted && !wroteList ? nil : todo
    }
}
