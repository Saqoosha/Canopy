import Foundation

/// Decides which subagent frames a Mac mirror page receives.
///
/// The CC webview hides a subagent's frame (`parent_tool_use_id` set) only when
/// its agent map knows the parent `Agent` call as a background one (`KH()` in the
/// 2.1.332 bundle). A mirror page builds that map from the `get_session` replay,
/// which starts at the last compact boundary. A background agent launched before
/// the boundary is therefore unknown to the mirror, and every frame it sends later
/// is drawn as a top-level row of the main conversation, while the primary page,
/// which saw the launch live, hides it. Measured 2026-12-01 on a session whose two
/// background agents were launched before a compaction.
///
/// So a mirror gets a subagent frame only while its parent `Agent` call is still
/// waiting for its `tool_result`, which is when the page draws it (a foreground
/// agent). The first `tool_result` ends that: either the agent finished, or the
/// call was a background launch and the result is its ack, after which the
/// primary page hides the agent's frames too. Nested agents follow the same rule
/// through the frames that are forwarded.
///
/// Pure value type so `_SidebarLogicProbe` can test it without a shim.
struct MirrorSubagentFilter {
    /// `Agent` calls whose subagent frames mirrors receive.
    private(set) var forwardedParents: Set<String> = []

    /// Feed one io_message; true when mirrors should receive it.
    mutating func observe(_ ioMsg: [String: Any]) -> Bool {
        let type = ioMsg["type"] as? String
        guard type == "assistant" || type == "user" else { return true }
        if let parent = ioMsg["parent_tool_use_id"] as? String, !forwardedParents.contains(parent) {
            return false
        }
        let content = (ioMsg["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        for block in content {
            switch block["type"] as? String {
            case "tool_use":
                if let name = block["name"] as? String, name == "Agent" || name == "Task",
                   let id = block["id"] as? String
                {
                    forwardedParents.insert(id)
                }
            case "tool_result":
                if let id = block["tool_use_id"] as? String { forwardedParents.remove(id) }
            default:
                break
            }
        }
        return true
    }
}
