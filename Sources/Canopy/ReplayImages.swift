import Foundation

/// Puts `Read` images back into a replayed conversation. From CC 2.1.353 the
/// extension drops them from every replay (it draws nothing for them), and
/// `ImagePreviewScript`'s thumbnails need them. The transcript still has them.
enum ReplayImages {
    /// The `Read` calls in `messages` whose result is a list with no image: a
    /// text file's result is a string, so these are the stripped ones.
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

    /// The image items of the wanted results. Only lines naming a wanted id are
    /// parsed; the rest of a large transcript is just scanned.
    static func images(for wanted: Set<String>, in transcript: Data) -> [String: [[String: Any]]] {
        var found: [String: [[String: Any]]] = [:]
        let key = Array("\"tool_use_id\":\"".utf8)
        transcript.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var start = 0
            while start < raw.count, found.count < wanted.count {
                let newline = memchr(base + start, 0x0A, raw.count - start)
                let end = newline.map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                defer { start = end + 1 }
                guard let hit = memmem(base + start, end - start, key, key.count) else { continue }
                let idStart = base.distance(to: UnsafeRawPointer(hit)) + key.count
                guard let quote = memchr(base + idStart, 0x22, end - idStart) else { continue }
                let id = String(decoding: raw[idStart..<base.distance(to: UnsafeRawPointer(quote))], as: UTF8.self)
                guard wanted.contains(id), found[id] == nil,
                      let line = try? JSONSerialization.jsonObject(with: Data(raw[start..<end])) as? [String: Any]
                else { continue }
                for block in blocks(line) where block["tool_use_id"] as? String == id {
                    let items = (block["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "image" } ?? []
                    if !items.isEmpty { found[id] = items }
                }
            }
        }
        return found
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
