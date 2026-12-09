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
/// A suggested task ignores the flag: Start always sends `new_conversation_tab`
/// with a `task`, and the extension delivers it with `notifyStartTask` to a new
/// panel the shim never shows. Through 2.1.339 `task` is the prompt string and
/// `start_task` is `{type:"start_task", prompt}`. From 2.1.340 `task` is
/// `{prompt, permissionMode?}` (`sessionMode()`), and `notifyStartTask` spreads
/// that object, so the page sets the mode before it sends the prompt. The page
/// holds `start_task` until its boot session exists. A pane answers a request
/// carrying a task itself (SSH included), opens a new conversation, and delivers
/// `start_task` when that page sends `init`. A blank prompt is not a task, and a
/// fork (session id set) ignores `task`. `permissionMode` is left out of the
/// frame when the task did not name one, which is also the frame an older page reads.
enum ConversationTabRouting {
    /// A suggested task's prompt, and the session mode it was made in when the
    /// extension named one (2.1.340+).
    struct SuggestedTask: Equatable, Sendable {
        /// Sent as the new session's first message. Kept as the extension sent it, spaces included.
        var prompt: String
        /// The session mode from 2.1.340. Nil for a string task, and when the task named none.
        var permissionMode: String?

        init(prompt: String, permissionMode: String? = nil) {
            self.prompt = prompt
            self.permissionMode = permissionMode
        }

        /// A prompt string (through 2.1.339) or `{prompt, permissionMode?}` (2.1.340+).
        /// Nil when the prompt is missing or blank. A blank or non-string mode is
        /// dropped and the prompt still counts; surrounding whitespace is not part of a mode.
        static func parsed(from payload: Any?) -> SuggestedTask? {
            let prompt: String
            var mode: String?
            if let text = payload as? String {
                prompt = text
            } else if let object = payload as? [String: Any], let text = object["prompt"] as? String {
                prompt = text
                if let raw = object["permissionMode"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { mode = trimmed }
                }
            } else {
                return nil
            }
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return SuggestedTask(prompt: prompt, permissionMode: mode)
        }
    }

    struct NewTab: Equatable {
        let requestId: String
        /// The forked session, a UUID; nil for a fresh conversation.
        let sessionId: String?
        /// Text for the new conversation's composer, not sent.
        let initialPrompt: String?
        /// A suggested task, sent as the new session's first message.
        /// Nil on a fork, as the extension ignores `task` when there is a session id,
        /// and nil when the prompt is blank.
        let task: SuggestedTask?
    }

    /// What a pane on another Mac asks that Mac to start. A fresh `task` is not
    /// part of that request: this Mac's page delivers it, mode included, after `init`,
    /// so an older Mac still starts a plain session and an older page still reads a prompt.
    enum MirrorTabPlan: Equatable {
        case fork(sessionId: String, prefill: String?)
        case fresh(cwd: String, prefill: String?, task: SuggestedTask?)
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
        // A fork ignores `task`. 2.1.340 only keeps the task when there is no session id.
        let task = sessionId == nil ? SuggestedTask.parsed(from: request["task"]) : nil
        return NewTab(requestId: requestId, sessionId: sessionId, initialPrompt: prompt, task: task)
    }

    /// A suggested task this pane should open itself, or nil.
    static func submittedTask(_ dict: [String: Any]) -> NewTab? {
        guard let tab = newTab(dict), tab.task != nil else { return nil }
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

    /// The page frame for `notifyStartTask`, inside the `from-extension` envelope
    /// `sendToWebView` would have added. Through 2.1.339 that request is
    /// `{type:"start_task", prompt}`. From 2.1.340 it also carries `permissionMode`
    /// when the suggestion's session had one, and the page sets that mode before
    /// sending. The key is left out when there is no mode, so an older page, which
    /// only reads `prompt`, sees the frame it always did. The page queues the
    /// frame until its boot session exists, then sends the prompt.
    static func startTaskFrame(for task: SuggestedTask) -> [String: Any] {
        var request: [String: Any] = ["type": "start_task", "prompt": task.prompt]
        if let mode = task.permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines), !mode.isEmpty {
            request["permissionMode"] = mode
        }
        return ["type": "from-extension",
                "message": [
                    "type": "request",
                    "channelId": "",
                    "requestId": "",
                    "request": request,
                ] as [String: Any]]
    }

    /// The page's `init`: the first message showing its listener is up.
    static func consumesStartTask(_ message: [String: Any]) -> Bool {
        message["type"] as? String == "request"
            && (message["request"] as? [String: Any])?["type"] as? String == "init"
    }

    /// Take a parked suggested task when `message` is the page's `init`.
    /// `canDeliver` false leaves `pending` in place. A second `init` returns nil:
    /// the page would send the prompt again.
    static func takeStartTask(pending: inout SuggestedTask?, message: [String: Any], canDeliver: Bool) -> SuggestedTask? {
        guard canDeliver, consumesStartTask(message), let task = pending else { return nil }
        pending = nil
        return task
    }
}
