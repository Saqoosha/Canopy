import Foundation

/// `JobSnapshot` on the two wires: the control protocol's `session_state` row
/// (`[String: Any]`) and the roster's Codable JSON. Times are whole unix
/// seconds on both, so the phone can format them with its own clock.
extension JobSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case label, done, total, etaAt, state, stalledSince, note, lastReadingAt, id, uncounted, startedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        done = try c.decode(Int.self, forKey: .done)
        total = try c.decode(Int.self, forKey: .total)
        etaAt = try c.decodeIfPresent(Int.self, forKey: .etaAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        state = try c.decode(JobState.self, forKey: .state)
        stalledSince = try c.decodeIfPresent(Int.self, forKey: .stalledSince).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        note = try c.decodeIfPresent(String.self, forKey: .note)
        lastReadingAt = try c.decodeIfPresent(Int.self, forKey: .lastReadingAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        uncounted = try c.decodeIfPresent(Bool.self, forKey: .uncounted) ?? false
        startedAt = try c.decodeIfPresent(Int.self, forKey: .startedAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(label, forKey: .label)
        try c.encode(done, forKey: .done)
        try c.encode(total, forKey: .total)
        try c.encodeIfPresent(etaAt.map { Int($0.timeIntervalSince1970) }, forKey: .etaAt)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(stalledSince.map { Int($0.timeIntervalSince1970) }, forKey: .stalledSince)
        try c.encodeIfPresent(note, forKey: .note)
        try c.encodeIfPresent(lastReadingAt.map { Int($0.timeIntervalSince1970) }, forKey: .lastReadingAt)
        if !id.isEmpty { try c.encode(id, forKey: .id) }
        if uncounted { try c.encode(true, forKey: .uncounted) }
        try c.encodeIfPresent(startedAt.map { Int($0.timeIntervalSince1970) }, forKey: .startedAt)
    }

    var wire: [String: Any] {
        var dict: [String: Any] = ["label": label, "done": done, "total": total, "state": state.rawValue]
        if let etaAt { dict["etaAt"] = Int(etaAt.timeIntervalSince1970) }
        if let stalledSince { dict["stalledSince"] = Int(stalledSince.timeIntervalSince1970) }
        if let note { dict["note"] = note }
        if let lastReadingAt { dict["lastReadingAt"] = Int(lastReadingAt.timeIntervalSince1970) }
        if !id.isEmpty { dict["id"] = id }
        if uncounted { dict["uncounted"] = true }
        if let startedAt { dict["startedAt"] = Int(startedAt.timeIntervalSince1970) }
        return dict
    }

    init?(wire: [String: Any]) {
        guard let label = wire["label"] as? String, let done = wire["done"] as? Int,
              let total = wire["total"] as? Int,
              let state = (wire["state"] as? String).flatMap(JobState.init(rawValue:)) else { return nil }
        let time = { (key: String) in (wire[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
        self.init(label: label, done: done, total: total, etaAt: time("etaAt"), state: state,
                  stalledSince: time("stalledSince"), note: wire["note"] as? String,
                  lastReadingAt: time("lastReadingAt"), id: wire["id"] as? String ?? "",
                  uncounted: wire["uncounted"] as? Bool ?? false, startedAt: time("startedAt"))
    }

    /// A session's jobs from a wire row: `jobs`, or from a daemon older than it, the one `job`.
    static func list(wire: [String: Any]) -> [JobSnapshot] {
        if let jobs = wire["jobs"] as? [[String: Any]] { return jobs.compactMap(JobSnapshot.init(wire:)) }
        return (wire["job"] as? [String: Any]).flatMap(JobSnapshot.init(wire:)).map { [$0] } ?? []
    }
}
