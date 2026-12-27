import Foundation

/// Finds the lines a session writes to be read aloud, as they are written: those that start with
/// `mark`. `turn_done` comes only with the whole reply, and without what was written before a tool call.
nonisolated struct SpokenLineScanner: Equatable, Sendable {
    /// The voice client asks the session for lines that start with this.
    static let mark = "🔊"
    private var line = ""

    /// Takes the `event` of a main-conversation `stream_event`; returns the lines it completes.
    mutating func take(_ event: [String: Any]) -> [String] {
        switch event["type"] as? String {
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], let text = delta["text"] as? String else { return [] }
            line += text
            guard text.utf8.contains(10) else { return [] }
            var lines = line.components(separatedBy: "\n")
            line = lines.removeLast()
            return lines.compactMap(Self.spoken)
        case "content_block_stop":
            defer { line = "" }
            return [line].compactMap(Self.spoken)
        case "message_start", "content_block_start":
            // What a cut-off message left behind is not part of this one.
            line = ""
            return []
        default:
            return []
        }
    }

    /// The words after the mark, or nil for any other line. Emphasis around the line is dropped.
    static func spoken(_ line: String) -> String? {
        guard let mark = line.range(of: mark), line[..<mark.lowerBound].allSatisfy({ " \t>*-_".contains($0) }) else { return nil }
        let emphasis = line[..<mark.lowerBound].filter { "*_".contains($0) }
        let words = line[mark.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: emphasis).union(.whitespacesAndNewlines))
        return words.isEmpty ? nil : words
    }
}
