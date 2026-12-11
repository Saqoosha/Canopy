import Foundation

/// How closed sidebar rows are grouped into sections. `.status` also splits
/// the Open block by `SidebarStatusGroup`; its closed rows group by date.
enum GroupingMode: String, CaseIterable {
    case date = "Date"
    case project = "Project"
    case env = "Env"
    case status = "Status"
}

/// The Open block's sections in `.status` mode, in display order: what the
/// user owes something to first. Each section keeps the rows' sidebar order.
enum SidebarStatusGroup: CaseIterable {
    case needsYou
    case unseen
    case working
    case idle

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .unseen: "Done · unseen"
        case .working: "Working"
        case .idle: "Idle"
        }
    }

    /// Whether a row shows `OpenSession.attentionLine`: only while it asks or
    /// is unseen. An error row (also Needs you) would show a stale line.
    static func showsAttentionLine(_ activity: SessionActivity) -> Bool {
        activity == .asking || activity == .unread
    }

    /// `.error` sits with `.asking`: both stay stuck until the user acts.
    /// `.background` sits with `.working`: alive, and not the user's turn.
    static func of(_ activity: SessionActivity) -> SidebarStatusGroup {
        switch activity {
        case .asking, .error: .needsYou
        case .unread: .unseen
        case .working, .background: .working
        case .idle, .empty: .idle
        }
    }

    /// Non-empty sections only. A launcher row has no session and is filed
    /// under `.idle`.
    static func sections(
        _ openRows: [SidebarRow],
        isUnread: (OpenSession.ID) -> Bool
    ) -> [(group: SidebarStatusGroup, rows: [SidebarRow])] {
        let grouped = Dictionary(grouping: openRows) { row -> SidebarStatusGroup in
            if case .open(let s) = row { return JobDisplay.statusGroup(SessionActivity.of(s, isUnread: isUnread(s.id)), jobs: s.jobs) }
            return .idle
        }
        return allCases.compactMap { group in
            grouped[group].map { (group, $0) }
        }
    }
}

/// When each open session entered its current `SidebarStatusGroup`, for the
/// elapsed time on its sidebar row. Only a group change restamps: working and
/// background are one group, so a turn that leaves a shell running keeps its
/// clock.
enum ActivityClock {
    struct Stamp: Equatable {
        let group: SidebarStatusGroup
        let since: Date
    }

    /// Sessions absent from `current` are dropped. A group change starts the
    /// clock now; otherwise an earlier seed (the daemon's stamp, so a GUI
    /// relaunch keeps the time) wins. Unseen counts as idle here: both run
    /// from the turn end, and the daemon has no unread set.
    static func advance(_ previous: [OpenSession.ID: Stamp],
                        current: [OpenSession.ID: SidebarStatusGroup],
                        now: Date,
                        seeds: [OpenSession.ID: Date] = [:]) -> [OpenSession.ID: Stamp] {
        current.reduce(into: [:]) { out, entry in
            let group = clockGroup(entry.value)
            let seed = min(seeds[entry.key] ?? now, now)
            if let old = previous[entry.key], old.group == group {
                out[entry.key] = Stamp(group: group, since: min(old.since, seed))
            } else {
                out[entry.key] = Stamp(group: group, since: previous[entry.key] == nil ? seed : now)
            }
        }
    }

    static func clockGroup(_ group: SidebarStatusGroup) -> SidebarStatusGroup {
        group == .unseen ? .idle : group
    }

    /// "now" under a minute, then whole minutes, hours, days.
    static func elapsed(since: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }
}

/// One of another Mac's open sessions, as the relay last reported it.
struct RemoteLiveSession: Hashable {
    let machineId: String
    let machineName: String
    let row: RosterSnapshot.Pane
    /// The publishing Mac has not been heard from for `RemoteRosterWatcher.staleThreshold`.
    let stale: Bool

    /// The CLI's own id, which `MirrorServer` matches an attach on; the process id only keeps the row's identity stable before the backfill.
    var sessionId: String { row.resumeId ?? row.sessionId }

    /// Idle when stale: a dot breathing "working" on a Mac that stopped
    /// publishing an hour ago is a lie.
    var activity: SessionActivity {
        stale ? .idle : (RosterSnapshot.activity(fromWireState: row.state) ?? .idle)
    }
}

/// One row in the sidebar list. Five flavours, all unified by Identifiable +
/// Hashable so `List(selection:)` can target any of them.
///
/// Sort order across a mixed array of rows:
///   1. all `.open` first (any origin), in insertion order (newest at
///      the bottom — browser-tab convention)
///   2. all closed rows (`.closedLocal` + `.closedCloud`) mixed, by
///      `lastModified` desc
///
/// Use `SidebarRow.sorted(_:)` to apply this consistently.
///
/// `.launcher` is the odd one out and deliberately so: it is a case
/// with no session behind it, and it exists purely to keep the Open block
/// readable as a map of the pane strip. A launcher pane used to have no row
/// at all, which broke that correspondence exactly when a launcher was open.
/// It carries a `PaneSlot.ID` rather than an index so it survives the pane
/// strip being re-ordered under it, and it is NOT produced by
/// `SessionStore.visibleRows`' own pipeline — it is interleaved in afterwards
/// by `SessionStore.interleavingLaunchers(into:panes:)`, which is what keeps
/// it out of `filter.apply` — a live pane the sidebar filter can hide would
/// put the map back where it started. (`deduped` drops only `.closedCloud`
/// rows and `hiddenIds` is applied to `recents`/`cloud` before any row is
/// built, so neither could ever have touched it.)
enum SidebarRow: Identifiable, Hashable {
    case open(OpenSession)
    case closedLocal(SessionEntry)
    case closedCloud(RemoteSession)
    /// A launcher pane, keyed by the `PaneSlot.ID` it renders.
    case launcher(PaneSlot.ID)
    /// Another Mac's open session, built by `SessionStore.remoteLiveSections`
    /// and rendered in its own per-machine section — never in `visibleRows`.
    case remoteLive(RemoteLiveSession)

    var id: String {
        switch self {
        case .open(let s): "open:\(s.id.uuidString)"
        case .closedLocal(let e): "local:\(e.id)"
        case .closedCloud(let r): "cloud:\(r.id)"
        case .launcher(let slot): "launcher:\(slot.uuidString)"
        case .remoteLive(let r): "remote:\(r.machineId):\(r.sessionId)"
        }
    }

    var title: String {
        switch self {
        case .open(let s): s.title
        case .closedLocal(let e): e.title
        case .closedCloud(let r): r.summary
        case .launcher: "New Session"
        case .remoteLive(let r): r.row.title
        }
    }

    /// The project a row belongs to — **the filter and grouping key, never the
    /// rendered subtitle**. `SidebarFilter.apply(to:)` compares it,
    /// `SidebarFilter.projects(in:)` builds the picker's options from it, and
    /// `Sidebar`'s `.project` grouping buckets on it, so anything that varies
    /// within one repository must stay out: appending the branch here splits
    /// one project into a bucket and a picker entry per branch. Use
    /// `displayProject` for anything the user reads.
    var project: String {
        switch self {
        case .open(let s):
            if case .local(let dir) = s.origin, GitWorktree.isManagedWorktree(dir) { return GitWorktree.repoName(for: dir) }
            return s.project
        case .closedLocal(let e):
            // The repo, not `projectName`: that one appends a worktree's
            // branch, which gave every closed worktree session its own
            // `.project` section and its own filter-picker entry.
            return GitWorktree.repoName(for: e.projectDirectory)
        case .closedCloud(let r):
            if let owner = r.repoOwner, let name = r.repoName {
                return "\(owner)/\(name)"
            }
            return r.repoName ?? "—"
        case .launcher:
            // Empty rather than a placeholder: `SidebarRowView` drops the
            // subtitle line entirely when this is empty, so the launcher row
            // doesn't reserve space for a second line it has nothing to say on.
            return ""
        case .remoteLive(let r):
            return r.row.project
        }
    }

    /// What the row's subtitle actually shows. Identical to `project` except
    /// for a local session, which appends the branch (an open one's from its
    /// VCS, a closed one's from its worktree path) so two
    /// sessions on two branches of one repo are distinguishable. Deliberately a
    /// second property rather than a change to `project`: the two answers
    /// serve opposite needs — grouping wants the coarsest label that still
    /// names the repo, the subtitle wants the finest one that names the work.
    var displayProject: String {
        switch self {
        case .open(let s): return s.projectLabel
        case .closedLocal(let e): return e.projectName
        case .closedCloud, .launcher, .remoteLive: return project
        }
    }

    /// Drives the closed-block sort order only. The open block ignores
    /// this field — it's sorted by insertion order in `sorted(_:)`.
    /// `.open` rows still expose `lastActiveAt` here so dedup / filter
    /// helpers can read a date from any row variant.
    var lastModified: Date {
        switch self {
        case .open(let s): s.lastActiveAt
        case .closedLocal(let e): e.timestamp
        case .closedCloud(let r): r.lastModified
        // Never consulted, by two separate mechanisms. `sorted(_:)`'s closed
        // block excludes `isOpen` rows itself, and `SidebarGrouping` only ever
        // sees closed rows because its single call site hands it `closedRows`
        // (`Sidebar.swift`) — it filters nothing of its own, so a future caller
        // passing every row would reach this. Only `SidebarFilter.apply`'s
        // lastActivity cutoff depends on running before the interleave.
        case .launcher: .distantFuture
        case .remoteLive(let r): Date(timeIntervalSince1970: TimeInterval(r.row.stateSince))
        }
    }

    /// "Belongs in the Open section", not "is an OpenSession" — a launcher
    /// row answers true here and matches no `case .open` pattern anywhere.
    /// Every consumer that wants a session still pattern-matches `.open`, so
    /// widening this doesn't silently hand them a row with no session.
    var isOpen: Bool {
        switch self {
        case .open, .launcher: true
        case .closedLocal, .closedCloud, .remoteLive: false
        }
    }

    /// Whether clicking this row can produce a session at all.
    ///
    /// Exhaustive rather than a single `if case`, so a new row kind has to
    /// decide instead of inheriting "yes" — the shape `rowMenu` already uses
    /// for renaming. `.closedLocal` answers no when its directory is gone
    /// (`ShimProcess.start` refuses a missing spawn cwd). `.remoteLive`
    /// answers no when `live` is false; a stale-but-live row stays openable
    /// so the user can still attach (the home Mac may have drifted, but the
    /// session may still be running).
    ///
    /// Static and pure so the probe reaches it; `SessionEntry.canOpen` is
    /// measured once by `loadAllSessions`, never per render.
    static func canOpen(_ row: SidebarRow) -> Bool {
        switch row {
        case .closedLocal(let entry): entry.canOpen
        case .remoteLive(let r): r.row.live
        case .open, .closedCloud, .launcher: true
        }
    }

    /// The row's "kind" for filtering: was this session born locally or in
    /// the cloud? An open session counts as `.local` (it lives here now); a
    /// closed cloud session counts as `.cloud`.
    enum Origin: String, CaseIterable, Hashable, Sendable {
        case local
        case cloud
    }

    var origin: Origin {
        switch self {
        case .open: .local
        case .launcher: .local
        case .closedLocal: .local
        case .closedCloud: .cloud
        // Never consulted: remote rows are built by SessionStore.remoteLiveSections
        // and never reach filter.apply or SidebarGrouping.
        case .remoteLive: .local
        }
    }

    /// Apply the canonical sort: open first **in insertion order** (newest
    /// at the bottom, browser-tab convention), then closed rows mixed
    /// (local + cloud) by lastModified desc.
    static func sorted(_ rows: [SidebarRow]) -> [SidebarRow] {
        let open = rows.filter { $0.isOpen } // preserve input order
        let closed = rows
            .filter { !$0.isOpen }
            .sorted { $0.lastModified > $1.lastModified }
        return open + closed
    }

    /// De-dup: drop any `.closedCloud` whose id appears in the local
    /// `teleportedFromMap` (keyed by local jsonl id, value = remote cloud id).
    /// Also drop cloud rows duplicated by an `.open` whose origin is
    /// `.teleportedFrom(...)`.
    static func deduped(
        _ rows: [SidebarRow],
        teleportedFromMap: [String: String]
    ) -> [SidebarRow] {
        let teleportedCloudIds = Set(teleportedFromMap.values)
        let openTeleportedCloudIds = Set(
            rows.compactMap { row -> String? in
                if case .open(let s) = row { return s.teleportedFromCloudId }
                return nil
            }
        )
        let drop = teleportedCloudIds.union(openTeleportedCloudIds)
        return rows.filter { row in
            if case .closedCloud(let r) = row { return !drop.contains(r.id) }
            return true
        }
    }
}
