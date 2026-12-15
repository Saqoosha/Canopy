import Foundation

/// What one Mac publishes about itself. A full snapshot every time — the
/// Durable Object replaces rather than merges, so a dropped update can never
/// leave the phone showing a pane that has since closed.
///
/// Carries one line of conversation content: `attentionLine`, what a session
/// last asked for or said, so the phone matches the sidebar. Until 2026-11-21
/// the roster carried none (the 2026-09-03 spec's roster section); Saqoosha
/// reversed that for the job ETA gauge (2026-11-21 spec). The event stream
/// already carried assistant text to the phone, so little new leaves the Mac.
/// Anything beyond that one line still needs its own decision.
struct RosterSnapshot: Codable, Equatable {
    struct Pane: Codable, Equatable, Hashable {
        let sessionId: String
        /// The CLI's own session id, which survives a Canopy restart while
        /// `sessionId` above does not. Optional because it is backfilled a
        /// moment after spawn — a pane published in that window has none yet,
        /// and the phone falls back to `sessionId` rather than showing nothing.
        let resumeId: String?
        let paneIndex: Int
        let title: String
        let project: String
        let state: String
        let stateSince: Int
        let contextPct: Int
        let model: String
        let messageCount: Int
        /// Whether an attach to this session can succeed right now: true
        /// exactly when a `ShimProcess` is running for it. Pane membership is
        /// not the test — a session displaced from its pane keeps its shim,
        /// and a `.dormant` one has a pane-less row and no shim.
        /// Absent from a Canopy older than the flag; decoded as true, which is
        /// what the attach server's test would have said for a session with a pane.
        let live: Bool
        /// `OpenSession.attentionLine`; absent while nil.
        let attentionLine: String?
        /// The headline of `jobs` (`JobDisplay.headline`), for a reader that shows one; absent while nil.
        let job: JobSnapshot?
        /// `OpenSession.jobs`; absent while empty.
        let jobs: [JobSnapshot]?

        /// The pane's jobs, from `jobs` or, from a Canopy older than it, `job`.
        var allJobs: [JobSnapshot] { jobs ?? job.map { [$0] } ?? [] }
        /// The CLI's peer name (`PeerNameStore`), so another Mac's mirror pane
        /// can show it; absent while the session has none.
        let peerName: String?

        private enum CodingKeys: String, CodingKey {
            case sessionId, resumeId, paneIndex, title, project, state, stateSince
            case contextPct, model, messageCount, live, attentionLine, job, jobs, peerName
        }

        init(sessionId: String, resumeId: String?, paneIndex: Int, title: String,
             project: String, state: String, stateSince: Int, contextPct: Int,
             model: String, messageCount: Int, live: Bool,
             attentionLine: String? = nil, jobs: [JobSnapshot] = [], peerName: String? = nil) {
            self.sessionId = sessionId
            self.resumeId = resumeId
            self.paneIndex = paneIndex
            self.title = title
            self.project = project
            self.state = state
            self.stateSince = stateSince
            self.contextPct = contextPct
            self.model = model
            self.messageCount = messageCount
            self.live = live
            self.attentionLine = attentionLine
            self.job = JobDisplay.headline(jobs)
            self.jobs = jobs.isEmpty ? nil : jobs
            self.peerName = peerName
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try c.decode(String.self, forKey: .sessionId)
            resumeId = try c.decodeIfPresent(String.self, forKey: .resumeId)
            paneIndex = try c.decode(Int.self, forKey: .paneIndex)
            title = try c.decode(String.self, forKey: .title)
            project = try c.decode(String.self, forKey: .project)
            state = try c.decode(String.self, forKey: .state)
            stateSince = try c.decode(Int.self, forKey: .stateSince)
            contextPct = try c.decode(Int.self, forKey: .contextPct)
            model = try c.decode(String.self, forKey: .model)
            messageCount = try c.decode(Int.self, forKey: .messageCount)
            live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? true
            attentionLine = try c.decodeIfPresent(String.self, forKey: .attentionLine)
            job = try c.decodeIfPresent(JobSnapshot.self, forKey: .job)
            jobs = try c.decodeIfPresent([JobSnapshot].self, forKey: .jobs).map { Array($0.prefix(JobSpec.perSessionLimit)) }
            peerName = try c.decodeIfPresent(String.self, forKey: .peerName)
        }
    }

    let machineId: String
    let displayName: String
    let publishedAt: Int
    let sessionPct: Int
    let weeklyPct: Int
    let panes: [Pane]
    /// False when the account has a weekly window but no 5-hour one
    /// (verified Ultra), so the phone hides its 5h meter instead of showing
    /// 0%. Optional and newer than `sessionPct`, which stays required on
    /// the wire: a phone that predates this field still decodes the roster.
    var hasSessionWindow: Bool? = nil
    /// Sessions the daemon's reaper stopped (`ReapedSessions`). They keep an Open
    /// row on this Mac but have no process, so `panes` leaves them out; another
    /// Mac lists them and resumes one on click. Absent from an older publisher;
    /// the phone does not read it.
    var dormant: [Pane]? = nil

    /// The most `dormant` rows published; the reaped list holds up to 200.
    static let dormantLimit = 20

    /// `reaped` as roster rows, newest first and at most `dormantLimit`, minus any
    /// session that is open again. Keyed by the CLI id, since a stopped session has
    /// no process id; `paneIndex` is -1 because none has a pane.
    static func dormantRows(_ reaped: [ControlProtocol.SessionRow], openResumeIds: Set<String>) -> [Pane] {
        let open = Set(openResumeIds.map { $0.lowercased() })
        return reaped.filter { !open.contains($0.resumeId.lowercased()) }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
            .prefix(dormantLimit).map { row in
            Pane(sessionId: row.resumeId, resumeId: row.resumeId, paneIndex: -1, title: row.title,
                 project: row.project, state: wireState(for: .idle), stateSince: Int(row.lastActiveAt),
                 contextPct: 0, model: row.model, messageCount: 0, live: false)
        }
    }

    /// The wire name for an activity state.
    ///
    /// Deliberately a `switch` rather than a raw value on `SessionActivity`:
    /// that enum belongs to the sidebar and the MacroPad, and giving it a
    /// wire representation would let a rename there change what the phone
    /// renders. The mapping lives here, where the probe pins it.
    ///
    /// `SessionActivity` carries a seventh case, `.empty`, for a pane slot
    /// with no session behind it (a launcher pane, on the pad only) — it is
    /// never returned by `SessionActivity.of(_:isUnread:)`, so a roster pane
    /// (built from open sessions by `rows(for:paneIndexes:)`) never carries it. The case still needs a branch to
    /// keep this switch exhaustive against the type it mirrors.
    static func wireState(for activity: SessionActivity) -> String {
        switch activity {
        case .empty: return "empty"
        case .idle: return "idle"
        case .working: return "working"
        case .background: return "background"
        case .asking: return "asking"
        case .unread: return "unread"
        case .error: return "error"
        }
    }

    /// Inverse of `wireState(for:)`. Nil for a name this build does not know.
    static func activity(fromWireState state: String) -> SessionActivity? {
        SessionActivity.allCases.first { wireState(for: $0) == state }
    }

    static func isLive(_ session: OpenSession) -> Bool { session.shim != nil }

    /// The sessions to publish, in the sidebar's Open-block order, each with its row index.
    /// Unpaned sessions keep their `openSessions` position; the paned positions are filled
    /// in strip order. Paned rows keep their strip index; unpaned rows are numbered after the
    /// highest one, because a launcher pane holds a strip position without a row. A `.mirror`
    /// origin is skipped: it is another Mac's session, and publishing it here would show it
    /// twice on the phone and route replies to a Mac that cannot inject them.
    static func rows(for openSessions: [OpenSession], paneIndexes: [OpenSession.ID: Int])
        -> [(session: OpenSession, paneIndex: Int)] {
        let published = openSessions.filter { if case .mirror = $0.origin { false } else { true } }
        var strip = published.compactMap { s in paneIndexes[s.id].map { (session: s, paneIndex: $0) } }
            .sorted { $0.paneIndex < $1.paneIndex }
            .makeIterator()
        var next = paneIndexes.values.max().map { $0 + 1 } ?? 0
        return published.map { session in
            if paneIndexes[session.id] != nil, let slot = strip.next() { return slot }
            defer { next += 1 }
            return (session, next)
        }
    }

    /// Session id → pane index, for the panes that hold a session.
    ///
    /// A launcher pane is skipped, and the index kept is its position in the
    /// STRIP — so a launcher sitting to the left does not renumber the panes
    /// after it. The phone's row order and Canopy's Cmd+1..9 then agree.
    static func paneIndexes(in panes: [PaneSlot]) -> [OpenSession.ID: Int] {
        var result: [OpenSession.ID: Int] = [:]
        for (index, slot) in panes.enumerated() {
            if case .session(let id) = slot.content { result[id] = index }
        }
        return result
    }
}
