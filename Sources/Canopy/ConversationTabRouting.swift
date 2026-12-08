import Foundation

/// Turns the CC webview's "open in a new tab" requests into Canopy panes.
///
/// The webview forks a conversation in place unless the host reports
/// `openNewInTab`, which the extension sets only for an editor panel. With it
/// on, a fork arrives as `new_conversation_tab`, and so does every other way to
/// start a conversation (the New session button included); the extension would
/// open each in a panel inside the shim that no pane shows. The flag also makes
/// the webview send `rename_tab`, whose title the shim would put on the row. So
/// a pane that opts in sets the flag in the host state sent to the page and
/// answers both requests itself, before they reach the session.
///
/// Extension 2.1.339's suggested task is the exception that does not check the
/// flag. Start calls `startNewConversationTab(undefined, undefined, undefined, prompt)`,
/// so the request is `new_conversation_tab` with a `task` and no session id
/// even on a pane that still forks in place. The extension then runs
/// `claude-vscode.editor.open` and, on the new panel, `notifyStartTask`, which
/// waits for that panel's own client and sends `{type:"start_task", prompt}`.
/// The page queues that until its boot session exists and sends the prompt
/// (`author: "pressed"`). A shim panel is never shown, so its client never
/// readies and the task is dropped. A pane answers a request that carries a
/// `task` itself — SSH included, which does not otherwise opt into tabs —
/// opens a new conversation, and delivers `start_task` when that page sends `init`.
enum ConversationTabRouting {
    struct NewTab: Equatable {
        let requestId: String
        /// The forked session, a UUID; nil for a fresh conversation.
        let sessionId: String?
        /// Text for the new conversation's composer, not sent.
        let initialPrompt: String?
        /// A suggested task's prompt (extension 2.1.339). Submitted as the new
        /// session's first message, and only when `sessionId` is nil: the
        /// extension reads `task` only for `windowHasNewLook && sessionId === undefined`.
        let task: String?

        /// Start on a suggested task: a fresh conversation whose first message is `task`.
        var submitsTask: Bool { sessionId == nil && task != nil }
    }

    /// What a pane on another Mac asks that Mac to start.
    enum MirrorTabPlan: Equatable {
        case fork(sessionId: String, prefill: String?)
        case fresh(cwd: String, prefill: String?, task: String?)
    }

    /// Request kinds answered here and never forwarded.
    static let answeredKinds: Set<String> = ["new_conversation_tab", "rename_tab"]

    /// `frame` with `openNewInTab` set on the host state it carries
    /// (`init_response`, `update_state`), or `frame` unchanged.
    static func patchingOpenNewInTab(_ frame: [String: Any]) -> [String: Any] {
        guard frame["type"] as? String == "from-extension",
              var message = frame["message"] as? [String: Any] else { return frame }
        let key: String
        switch message["type"] as? String {
        case "response": key = "response"
        case "request": key = "request"
        default: return frame
        }
        guard var body = message[key] as? [String: Any],
              ["init_response", "update_state"].contains(body["type"] as? String ?? ""),
              var state = body["state"] as? [String: Any] else { return frame }
        state["openNewInTab"] = true
        body["state"] = state
        message[key] = body
        var out = frame
        out["message"] = message
        return out
    }

    /// The host's folder (`defaultCwd`) in the state `frame` carries, or nil: on a
    /// mirror pane, the only place this Mac learns the other Mac's folder.
    static func hostCwd(_ frame: [String: Any]) -> String? {
        guard frame["type"] as? String == "from-extension",
              let message = frame["message"] as? [String: Any],
              let body = (message["response"] ?? message["request"]) as? [String: Any],
              ["init_response", "update_state"].contains(body["type"] as? String ?? ""),
              let cwd = (body["state"] as? [String: Any])?["defaultCwd"] as? String,
              cwd.hasPrefix("/") else { return nil }
        return cwd
    }

    /// The kind and id of a webview→host request answered here, or nil.
    static func answeredRequest(_ dict: [String: Any]) -> (kind: String, requestId: String)? {
        guard dict["type"] as? String == "request",
              let requestId = dict["requestId"] as? String,
              let kind = (dict["request"] as? [String: Any])?["type"] as? String,
              answeredKinds.contains(kind) else { return nil }
        return (kind, requestId)
    }

    /// A `new_conversation_tab` request, or nil.
    static func newTab(_ dict: [String: Any]) -> NewTab? {
        guard let (kind, requestId) = answeredRequest(dict), kind == "new_conversation_tab",
              let request = dict["request"] as? [String: Any] else { return nil }
        // The extension itself opens nothing for an id that is not a UUID.
        let sessionId = request["sessionId"] as? String
        if let sessionId, UUID(uuidString: sessionId) == nil { return nil }
        let prompt = (request["initialPrompt"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let task = (request["task"] as? String).flatMap { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return NewTab(requestId: requestId, sessionId: sessionId, initialPrompt: prompt, task: task)
    }

    /// A suggested task this pane should open itself, or nil. A fork's session id
    /// drops `task`, matching the extension.
    static func submittedTask(_ dict: [String: Any]) -> NewTab? {
        guard let tab = newTab(dict), tab.submitsTask else { return nil }
        return tab
    }

    /// The frame that answers request `requestId` of `kind`, as the extension would.
    static func response(kind: String, requestId: String) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "response", "requestId": requestId,
                     "response": ["type": kind + "_response"]] as [String: Any]]
    }

    /// How a mirror pane's tab is opened on the other Mac. Nil when a fresh
    /// conversation has no folder yet (`hostCwd` arrives with the page's host state).
    static func mirrorTabPlan(_ tab: NewTab, hostCwd: String?) -> MirrorTabPlan? {
        if let sessionId = tab.sessionId {
            return .fork(sessionId: sessionId, prefill: tab.initialPrompt)
        }
        guard let hostCwd else { return nil }
        return .fresh(cwd: hostCwd, prefill: tab.initialPrompt, task: tab.task)
    }

    /// The page frame for `notifyStartTask`: `{type:"start_task", prompt}` inside
    /// the `from-extension` envelope `sendToWebView` would have added. The page
    /// queues it until its boot session exists, then sends the prompt.
    static func startTaskFrame(prompt: String) -> [String: Any] {
        ["type": "from-extension",
         "message": [
            "type": "request",
            "channelId": "",
            "requestId": "",
            "request": ["type": "start_task", "prompt": prompt],
         ] as [String: Any]]
    }

    /// The page's `init`: its message listener is up and its boot session is not,
    /// which is when `start_task` has to be waiting.
    static func consumesStartTask(_ message: [String: Any]) -> Bool {
        message["type"] as? String == "request"
            && (message["request"] as? [String: Any])?["type"] as? String == "init"
    }

    /// Take a parked suggested task when `message` is the page's `init`.
    /// `canDeliver` false leaves `pending` in place. A second `init` returns nil:
    /// the page would send the prompt again.
    static func takeStartTask(pending: inout String?, message: [String: Any], canDeliver: Bool) -> String? {
        guard canDeliver, consumesStartTask(message), let prompt = pending else { return nil }
        pending = nil
        return prompt
    }
}
