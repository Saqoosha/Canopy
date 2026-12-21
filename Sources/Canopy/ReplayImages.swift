import Foundation

/// Puts `Read` images back into a replayed conversation. The extension drops
/// them (seen in CC 2.1.353), since it draws nothing for them, and
/// `ImagePreviewScript`'s thumbnails need them. The transcript still has them.
/// `read-images.js` in the shim does the same for a live result.
enum ReplayImages {
    /// The `Read` calls in `messages` whose result is a list with no image. A
    /// text file's result is a string; a PDF's is a list too, and finds nothing.
    static func strippedReads(_ messages: [[String: Any]]) -> Set<String> {
        var reads = Set<String>(), stripped = Set<String>()
        for message in messages {
            for block in blocks(message) {
                switch block["type"] as? String {
                case "tool_use" where block["name"] as? String == "Read":
                    if let id = block["id"] as? String { reads.insert(id) }
                case "tool_result":
                    guard let id = block["tool_use_id"] as? String, reads.contains(id),
                          let items = block["content"] as? [[String: Any]],
                          !items.contains(where: { $0["type"] as? String == "image" }) else { continue }
                    stripped.insert(id)
                default:
                    break
                }
            }
        }
        return stripped
    }

    /// The image items of the wanted results. Read from the end, where a replay's
    /// newest page is, and only as far back as the oldest wanted result. The CLI
    /// writes each tool result as its own `user` line, so a line's first id decides.
    static func images(for wanted: Set<String>, in transcript: Data, window: Int = 4 << 20) -> [String: [[String: Any]]] {
        var found: [String: [[String: Any]]] = [:]
        var remaining = wanted
        transcript.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            func index(of byte: Int32, from: Int, to: Int) -> Int? {
                memchr(base + from, byte, to - from).map { base.distance(to: UnsafeRawPointer($0)) }
            }
            var end = raw.count
            var span = window
            while end > 0, !remaining.isEmpty {
                // Whole lines only: the window starts after its first newline, and grows when it has none.
                var start = max(0, end - span)
                if start > 0 {
                    guard let newline = index(of: 0x0A, from: start, to: end), newline + 1 < end else {
                        span *= 2
                        continue
                    }
                    start = newline + 1
                }
                var line = start
                while line < end, !remaining.isEmpty {
                    let next = index(of: 0x0A, from: line, to: end) ?? end
                    if let (id, items) = result(in: raw[line..<next], wanted: remaining) {
                        remaining.remove(id)
                        if !items.isEmpty { found[id] = items }
                    }
                    line = next + 1
                }
                end = start
                span = window
            }
        }
        return found
    }

    private static let idKey = Array("\"tool_use_id\":\"".utf8)

    /// The wanted result a transcript line holds, with its images (none for a PDF).
    private static func result(in line: Slice<UnsafeRawBufferPointer>, wanted: Set<String>) -> (String, [[String: Any]])? {
        let bytes = UnsafeRawBufferPointer(rebasing: line)
        guard let base = bytes.baseAddress, let hit = memmem(base, bytes.count, idKey, idKey.count) else { return nil }
        let idStart = base.distance(to: UnsafeRawPointer(hit)) + idKey.count
        guard let quote = memchr(base + idStart, 0x22, bytes.count - idStart) else { return nil }
        let id = String(decoding: bytes[idStart..<base.distance(to: UnsafeRawPointer(quote))], as: UTF8.self)
        guard wanted.contains(id),
              let entry = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
              entry["type"] as? String == "user",
              let block = blocks(entry).first(where: { $0["tool_use_id"] as? String == id }) else { return nil }
        return (id, (block["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "image" } ?? [])
    }

    static func restoring(_ messages: [[String: Any]], images: [String: [[String: Any]]]) -> [[String: Any]] {
        messages.map { entry in
            guard entry["type"] as? String == "user", var body = entry["message"] as? [String: Any],
                  let content = body["content"] as? [[String: Any]] else { return entry }
            body["content"] = content.map { block -> [String: Any] in
                guard let id = block["tool_use_id"] as? String, let restored = images[id],
                      let items = block["content"] as? [[String: Any]] else { return block }
                var block = block
                block["content"] = items + restored
                return block
            }
            var entry = entry
            entry["message"] = body
            return entry
        }
    }

    private static func blocks(_ entry: [String: Any]) -> [[String: Any]] {
        (entry["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
    }
}
