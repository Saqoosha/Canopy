import Foundation

/// Messages handed to the CLI while a turn runs (`send_message` with `duringTurn`),
/// until the turn that answers them ends.
///
/// The CLI takes such a message at the turn's next tool result, and echoes it
/// with the uuid it was sent under at that moment. One that comes too late (the
/// model was writing its last words) is echoed after the turn's `result`, and
/// starts a turn of its own. So the echo is what says which turn answers it.
/// Measured on CLI 2.1.340.
nonisolated struct JoiningReplies: Equatable, Sendable {
    enum Echo: Equatable, Sendable {
        /// The running turn answers it too.
        case joined
        /// It came after the turn ended, and this one is its own.
        case startedTurn(replyId: String)
    }

    private struct Entry: Equatable, Sendable {
        var uuid: String
        var replyId: String
        var hasJoined = false
    }

    private var entries: [Entry] = []

    /// Sent and not answered yet, oldest first.
    var replyIds: [String] { entries.map(\.replyId) }

    /// Whether the CLI is about to start a turn for one that came too late. It does so right after a
    /// `result`; a prompt sent in that gap would be taken for the one being answered. Bounded, so an
    /// echo that never comes holds nothing back for good.
    func isDue(turnEndedAt: Date, now: Date) -> Bool {
        entries.contains { !$0.hasJoined } && now.timeIntervalSince(turnEndedAt) < 5
    }

    mutating func add(uuid: String, replyId: String) {
        entries.append(Entry(uuid: uuid, replyId: replyId))
    }

    /// Books the CLI's echo of a user message. Nil: not one of these.
    mutating func echo(uuid: String?, turnInFlight: Bool) -> Echo? {
        guard let uuid, let index = entries.firstIndex(where: { $0.uuid == uuid && !$0.hasJoined }) else { return nil }
        guard turnInFlight else { return .startedTurn(replyId: entries.remove(at: index).replyId) }
        entries[index].hasJoined = true
        return .joined
    }

    /// The messages the turn that just ended has answered.
    mutating func takeJoined() -> [String] {
        let joined = entries.filter(\.hasJoined).map(\.replyId)
        entries.removeAll(where: \.hasJoined)
        return joined
    }

    mutating func removeAll() { entries = [] }
}
