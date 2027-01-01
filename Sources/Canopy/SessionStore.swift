import AppKit
import Foundation
import Observation
import SwiftUI
import WebKit
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "SessionStore")

/// Identifies what the detail pane should render.
enum SessionSelection: Hashable {
    case launcher
    case session(UUID)
}

/// Top-level state for the single-window sidebar shell. Owns the open
/// sessions, knows what's selected, and remembers what's available to open
/// (recent local jsonls + cloud sessions).
///
/// Real method bodies for `openLocal`, `openCloud`, `openNew`, and
/// `closeSession` land in PR 2 (when the sidebar UI exists to drive them).
/// PR 1 only sets up the type and the read-only computed views the UI will
/// bind to.
@Observable
@MainActor
final class SessionStore {
    /// Weakly held global reference. AppKit-side code (the Cmd+W keyDown
    /// monitor in `AppDelegate`) reads `activeSession` from a closure that
    /// has no SwiftUI environment to receive an injected store. Set in
    /// `init`; auto-cleared on deinit via the weak ref.
    nonisolated(unsafe) static weak var shared: SessionStore?

    /// Open sessions. Usually live — shim up or spawning, webview mounted,
    /// switched to instantly — but a launch-restored session with no pane is
    /// `.dormant`: an open row with no shim and no webview until a pane takes
    /// it, at which point switching to it costs a full spawn.
    private(set) var openSessions: [OpenSession] = []

    /// What the detail pane is showing right now. Defaults to launcher.
    var selection: SessionSelection = .launcher

    /// Cmd+Shift+N asked for a launcher on No folder, and none has taken it yet.
    private(set) var launcherWantsNoFolder = false

    /// Horizontal panes in the detail column. Left-to-right order. Every
    /// entry's sessionId must be present in openSessions; the store enforces
    /// this via closePane / auto-close on session drop.
    private(set) var panes: [PaneSlot] = []

    /// Index into `panes` for the currently focused pane. Always a valid
    /// index when panes is non-empty. Undefined (0) while panes is empty.
    private(set) var focusedPaneIndex: Int = 0

    /// Sessions that finished a turn with no deliberate act on them since. Rendered as the green `SessionActivity.unread` dot in the
    /// sidebar and as the green LED on the MacroPad.
    ///
    /// Every open session is marked on finish, paned or not — focus is not
    /// an input to marking, only to clearing.
    /// Clearing needs four things at once — three independent signals, plus
    /// an ordering constraint over the same events as the first:
    /// a deliberate act *on that session* — typing into its pane, clicking
    /// it, focusing it (by sidebar click, Cmd+1..9, Cmd+Opt+arrow,
    /// Cmd+Shift+[/] cycling, or its MacroPad key); that act being NEWER
    /// than the mark it would clear; a human recently present AT THE
    /// MACHINE, by either OS-level input (system-wide, any app) or a
    /// MacroPad key press (the pad has no HID interface, so those two are
    /// tracked separately and the more recent one wins); and Canopy actually
    /// being the app that human is LOOKING AT. The second is the one that
    /// looks redundant and is not: the keystroke that SENDS a prompt is an
    /// act on that session, so without an ordering rule it cleared the
    /// completion of the very turn it started, and no turn that finished
    /// while the user was still nearby could ever light up. Attribution alone used to be
    /// enough, and wasn't: focusing a pane and then walking away for an hour
    /// is still "focused", not "here". System-wide presence without app
    /// activation isn't enough either, and a later branch shipped exactly
    /// that gap: typing into another app after last touching a session in
    /// Canopy keeps system-wide input "recent" and would clear a mark on a
    /// session nobody was looking at. See `MacroPadUnreadTracker.update`'s
    /// doc for the full four-combination argument and why none of the three
    /// SIGNALS can stand in for another — the ordering condition is not one
    /// of those three and is argued separately, on `markSeq`.
    ///
    /// "Deliberate" is now load-bearing rather than aspirational: a pane can
    /// become focused with nobody at the desk (a crashed session's pane
    /// closes and hands focus to whatever pane is left), and
    /// `MacroPadController.refresh()` only counts that as the attribution
    /// half of clearing when presence is *already* satisfied at the moment
    /// the change is observed — a genuine click or keypress qualifies for
    /// free, an autonomous focus change does not. See
    /// `lastObservedFocusedSessionId`'s doc on that type for the failure
    /// this closes.
    ///
    /// The store only *holds* this; the edge detection that produces it lives
    /// in `MacroPadUnreadTracker`, driven by `MacroPadController`. It lives
    /// here rather than in the controller because the sidebar and the pad must
    /// never disagree about what a color means — a green key with no green dot
    /// would make the pad look broken. The controller runs whether or not a
    /// pad is plugged in, so the sidebar's dot does not depend on the hardware.
    ///
    /// `private(set)` for the same reason as `focusedPaneIndex`: the set has an
    /// invariant (⊆ `openSessions`) that only the tracker maintains, and a
    /// second writer would strand a green dot on a session that is gone.
    private(set) var unreadSessionIds: Set<OpenSession.ID> = []

    /// Sole entry point for `unreadSessionIds`. Called by `MacroPadController`
    /// after `MacroPadUnreadTracker` has recomputed the set from a complete
    /// session list.
    func setUnreadSessionIds(_ ids: Set<OpenSession.ID>, now: Date = Date()) {
        let cleared = unreadSessionIds.subtracting(ids)
        if !cleared.isEmpty { lastUnreadClear = (cleared, now) }
        unreadSessionIds = ids
    }

    /// The unread sessions whose finished jobs have not been seen (`MacroPadUnreadTracker.unseenJobs`):
    /// their rows show the done bars. Written only by `MacroPadController`.
    var unseenJobSessionIds: Set<OpenSession.ID> = []

    /// Sessions whose unread mark the last change removed, and when. Cmd+J
    /// reads it: the keystroke itself clears the current session's mark first.
    @ObservationIgnored private(set) var lastUnreadClear: (ids: Set<OpenSession.ID>, at: Date)?
    static let unreadClearGrace: TimeInterval = 2

    /// See `ActivityClock`. Read by the sidebar rows; written only by
    /// `trackActivityClock`.
    private(set) var activityStamps: [OpenSession.ID: ActivityClock.Stamp] = [:]
    @ObservationIgnored private var activityClockStarted = false

    /// GUI only: the sidebar starts it when it appears. Re-arms itself on every
    /// change to a session's activity flags, the open list, or the unread set.
    func startActivityClock() {
        guard !activityClockStarted else { return }
        activityClockStarted = true
        trackActivityClock()
    }

    private func trackActivityClock() {
        let (current, seeds) = withObservationTracking {
            let unread = unreadSessionIds
            let groups = Dictionary(openSessions.map {
                ($0.id, SidebarStatusGroup.of(SessionActivity.of($0, isUnread: unread.contains($0.id))))
            }, uniquingKeysWith: { first, _ in first })
            let seeds = Dictionary(openSessions.compactMap { s in s.daemonActivitySince.map { (s.id, $0) } },
                                   uniquingKeysWith: { first, _ in first })
            return (groups, seeds)
        } onChange: { [weak self] in
            // Fires before the mutation lands; re-read on the next turn.
            Task { @MainActor [weak self] in self?.trackActivityClock() }
        }
        let next = ActivityClock.advance(activityStamps, current: current, now: Date(), seeds: seeds)
        if next != activityStamps { activityStamps = next }
    }

    /// The Open block as the sidebar draws it: one unnamed section in sidebar
    /// order, or the `SidebarStatusGroup` sections in `.status` mode.
    /// Cmd+Ctrl+1–9 reads the same order.
    func openSections(_ openRows: [SidebarRow]) -> [(group: SidebarStatusGroup?, rows: [SidebarRow])] {
        guard groupingMode == .status else { return openRows.isEmpty ? [] : [(nil, openRows)] }
        let unread = unreadSessionIds
        return SidebarStatusGroup.sections(openRows) { unread.contains($0) }
            .map { (group: Optional($0.group), rows: $0.rows) }
    }

    static let paneAbsoluteCap: Int = 6
    /// Includes the 8pt drag target from PaneDivider's ZStack; the 1pt visible line is centered inside.
    static let paneDividerWidth: CGFloat = 8
    static let paneDefaultWidth: CGFloat = 800
    static let paneMinDragWidth: CGFloat = 100

    var focusedPane: PaneSlot? {
        guard panes.indices.contains(focusedPaneIndex) else { return nil }
        return panes[focusedPaneIndex]
    }

    /// The session in the focused pane, nil for a launcher or no pane.
    var focusedPaneSessionId: OpenSession.ID? {
        if case .session(let id) = focusedPane?.content { return id }
        return nil
    }

    /// The focused pane's session when the X pull-down would offer Stop for it.
    var focusedPaneStoppableSession: OpenSession? {
        guard let id = focusedPaneSessionId,
              let session = openSessions.first(where: { $0.id == id }),
              Self.canStop(session), !session.isStopping else { return nil }
        return session
    }

    /// File > Stop Session (Cmd+Opt+W): the X pull-down's Stop, for the focused pane.
    func stopFocusedPaneSession() {
        guard let session = focusedPaneStoppableSession else { return }
        stopSession(session.id)
    }

    func paneIndex(forSession id: OpenSession.ID) -> Int? {
        panes.firstIndex { if case .session(let sid) = $0.content { return sid == id } else { return false } }
    }

    /// Local JSONL history, refreshed via `refreshRecents()`.
    private(set) var recents: [SessionEntry] = [] {
        didSet { closedLocalMatches = nil }
    }

    /// The sidebar's search query. Non-empty switches the closed rows from
    /// `recents` (capped at `maxSessionsToKeep`) to `searchIndex`, which holds
    /// every session on disk — the cap is what makes older sessions unfindable.
    var searchText = "" {
        didSet {
            if !wasSearching(oldValue), isSearching { refreshSearchIndex() }
        }
    }

    /// Whitespace alone is not a query.
    var isSearching: Bool { wasSearching(searchText) }
    private func wasSearching(_ text: String) -> Bool { !SessionSearch.terms(text).isEmpty }

    /// Every local session, uncapped. Built on the first keystroke of each
    /// search and kept (stale) while the next build runs.
    private(set) var searchIndex: [SessionEntry]? {
        didSet { closedLocalMatches = nil }
    }
    private(set) var isBuildingSearchIndex = false
    private var searchIndexRebuildPending = false

    /// Bumped by Find Session (Cmd+F); the sidebar focuses its field on change.
    var searchFocusRequest = 0

    func refreshSearchIndex() {
        guard !isBuildingSearchIndex else { searchIndexRebuildPending = true; return }
        isBuildingSearchIndex = true
        Task {
            let started = Date()
            let all = await Task.detached {
                ClaudeSessionHistory.loadAllSessions(keep: .max, scanLimit: .max)
            }.value
            logger.notice("Search index: \(all.count, privacy: .public) sessions in \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
            searchIndex = all
            isBuildingSearchIndex = false
            if searchIndexRebuildPending {
                searchIndexRebuildPending = false
                refreshSearchIndex()
            }
        }
    }

    /// Closed local sessions to show. While searching, `recents` is laid over
    /// the index so a rename or a close since the last build shows at once.
    static func closedSource(searching: Bool, recents: [SessionEntry],
                             searchIndex: [SessionEntry]?) -> [SessionEntry] {
        guard searching, let searchIndex else { return recents }
        let recentIds = Set(recents.map(\.id))
        return recents + searchIndex.filter { !recentIds.contains($0.id) }
    }

    /// `closedSource` minus hidden rows, matched against `terms`. Keyed on `terms`;
    /// the didSets of `recents`, `searchIndex` and `hiddenIds` clear it. Open
    /// sessions are `@Observable` objects and stay out.
    @ObservationIgnored private var closedLocalMatches: (terms: [String], entries: [SessionEntry])?

    private func closedLocalMatching(_ terms: [String]) -> [SessionEntry] {
        // Read every input even on a hit: these reads are what register the
        // caller's observation, so skipping them would stop the sidebar updating.
        let recents = recents, searchIndex = searchIndex, hiddenIds = hiddenIds
        if let cached = closedLocalMatches, cached.terms == terms { return cached.entries }
        // A query that narrows the cached one ("gam" → "gamma t") can only keep
        // rows it already kept, so only those are matched again.
        let source = closedLocalMatches.flatMap { cached in
            SessionSearch.narrows(terms, cached.terms) ? cached.entries : nil
        } ?? Self.closedSource(searching: !terms.isEmpty, recents: recents, searchIndex: searchIndex)
            .filter { !hiddenIds.contains($0.id) }
        let entries = terms.isEmpty ? source : source.filter { SessionSearch.matches(terms, .closedLocal($0)) }
        closedLocalMatches = (terms, entries)
        return entries
    }

    /// Cloud (claude.ai/code) sessions, refreshed via `refreshCloud()`.
    private(set) var cloud: [RemoteSession] = []

    /// Other Macs' latest roster snapshots, keyed by machine id. Written only
    /// by `RemoteRosterWatcher`; read by the sidebar and by the mirror-state
    /// feed. A machine that has stopped publishing keeps its last snapshot,
    /// and the sidebar shows it dimmed once it is stale.
    var remoteRosters: [String: RosterSnapshot] = [:]
    /// The machine ids the relay listed, minus this Mac, in the order it gave
    /// them. A machine here with no `remoteRosters` entry yet renders as
    /// loading.
    var remoteMachineIds: [String] = []
    /// The time remote rows are judged stale against. Advanced by
    /// `RemoteRosterWatcher` on a timer, so a Mac that stops publishing is
    /// dimmed without waiting for something else to re-render the sidebar.
    var remoteClock = Date()

    struct RemoteMachineSection: Identifiable {
        let machineId: String
        let title: String
        let rows: [SidebarRow]
        let loading: Bool
        /// Sessions left out of `rows` because they are already open here.
        var attachedCount = 0
        var id: String { machineId }
    }

    /// Other Macs' rows, one section per listed machine, in the relay's order.
    /// Pure so the probe pins the drop rule: a session this Mac has already
    /// attached to has a pane and an Open row, so its remote row would be a
    /// duplicate — the teleported-cloud-row rule, one hop over.
    static func remoteLiveSections(rosters: [String: RosterSnapshot], machineIds: [String],
                                   attached: Set<String>, now: Date) -> [RemoteMachineSection] {
        machineIds.map { id in
            guard let snapshot = rosters[id] else {
                return RemoteMachineSection(machineId: id, title: id, rows: [], loading: true)
            }
            let stale = RemoteRosterWatcher.isStale(snapshot, now: now)
            var attachedCount = 0
            let rows = (snapshot.panes + (snapshot.dormant ?? [])).compactMap { pane -> SidebarRow? in
                let live = RemoteLiveSession(machineId: id, machineName: snapshot.displayName, row: pane, stale: stale)
                let hidden = attached.contains("\(id):\(live.sessionId)") || attached.contains("\(id):\(pane.sessionId)")
                if hidden { attachedCount += 1 }
                return hidden ? nil : .remoteLive(live)
            }
            return RemoteMachineSection(machineId: id, title: snapshot.displayName, rows: rows, loading: false,
                                        attachedCount: attachedCount)
        }
    }

    /// What an empty remote section says: "none" only when that Mac really
    /// has nothing, since a session open in a pane here is not "none".
    static func remoteEmptyText(attachedCount: Int) -> String {
        switch attachedCount {
        case ...0: "No open sessions"
        case 1: "1 session, already open here"
        default: "\(attachedCount) sessions, all already open here"
        }
    }

    /// Other Macs' rows for the sidebar, judged stale against `remoteClock`.
    var remoteLiveSections: [RemoteMachineSection] {
        // Keyed by the origin's process id too, which `attach_ok` reports:
        // a new session's resumeId is a placeholder the origin later replaces.
        let attached = Set(openSessions.flatMap { s -> [String] in
            guard let t = s.origin.mirrorTarget else { return [] }
            return ["\(t.machineId):\(s.resumeId)"] + (s.mirrorHostSessionId.map { ["\(t.machineId):\($0)"] } ?? [])
        })
        return Self.remoteLiveSections(rosters: remoteRosters, machineIds: remoteMachineIds, attached: attached, now: remoteClock)
    }

    /// The peer name to show for an open session: the local CLI's, or for a
    /// mirror the one its home Mac publishes (`noteRemoteState`).
    func peerName(for session: OpenSession) -> String? {
        if session.origin.mirrorTarget != nil { return session.mirrorPeerName }
        return PeerNameStore.shared.name(forResumeId: session.resumeId)
    }

    /// The Mac name a mirror row shows; nil for any other origin.
    func mirrorMachineName(for session: OpenSession) -> String? {
        guard let machineId = session.origin.mirrorTarget?.machineId else { return nil }
        return session.statusBar.mirrorMachine ?? remoteRosters[machineId]?.displayName ?? machineId
    }

    /// Drops a mirror's job and peer name once its home Mac's roster is gone or stale,
    /// so a lost link does not leave an ETA counting down forever.
    func expireMirrorState() {
        for session in openSessions {
            guard let machineId = session.origin.mirrorTarget?.machineId else { continue }
            if remoteMachineIds.contains(machineId), let roster = remoteRosters[machineId],
               !RemoteRosterWatcher.isStale(roster, now: remoteClock) { continue }
            if !session.jobs.isEmpty { session.jobs = [] }
            if session.mirrorPeerName != nil { session.mirrorPeerName = nil }
        }
    }

    /// Why an attach cannot even start, or nil when this Mac holds the peer's
    /// address and password.
    func remoteAttachRefusal(machineId: String, machineName: String) -> String? {
        guard let address = CanopySettings.shared.mirrorPeers[machineId],
              MirrorAccess.parseHostPort(address) != nil,
              MirrorAccess.peerToken(machineId: machineId) != nil else {
            return "Paste \(machineName)'s connection in Settings › Remote first."
        }
        return nil
    }

    static func mirrorFailureMessage(reason: String, machineName: String) -> String {
        switch reason {
        case "unauthorized": "\(machineName) rejected the password. Paste its connection again in Settings › Remote."
        case "no such session": "That session is no longer running on \(machineName)."
        case MirrorOpenRequest.notOpenable: "\(machineName) could not open that session: its folder or transcript is gone."
        case MirrorOpenRequest.startFailed: "\(machineName) could not start the session. Check Canopy on that Mac."
        default: "\(machineName) refused the attach: \(reason)"
        }
    }

    /// This Mac's daemon refusing to resume one of its own sessions. Says which half is missing when
    /// it can: the common case is a worktree removed after its PR merged while the pane stayed open,
    /// which an update restart then cannot bring back.
    static func localOpenFailureMessage(
        folder: URL,
        folderExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> String {
        guard folderExists(folder) else {
            let path = (folder.path as NSString).abbreviatingWithTildeInPath
            return "Could not resume the session: its folder \(path) was removed."
        }
        return "Could not resume the session: its folder or transcript is gone."
    }

    /// A reason that arrives after the attach succeeded: the session ended, nothing was refused (#278).
    static func mirrorEndedMessage(reason: String, machineName: String) -> String {
        "The session on \(machineName) stopped: \(reason)"
    }

    /// The sidebar banner's text. `offersSettings` is false when Settings cannot help, as for a session stopped elsewhere.
    struct RemoteNotice: Equatable {
        let message: String
        var offersSettings = true
    }

    /// The most recent attach refusal, for the sidebar banner: no pairing, or a pane whose attach failed.
    var remoteAttachError: RemoteNotice?

    func openRemoteLive(_ remote: RemoteLiveSession, target: PaneTarget) {
        if let existing = openSessions.first(where: {
            $0.origin.mirrorTarget?.machineId == remote.machineId && $0.resumeId == remote.sessionId
        }) {
            switch target {
            case .focused: select(.session(existing.id))
            case .newPane:
                if !openInNewPane(existing.id) {
                    if panes.count >= Self.paneAbsoluteCap { showCapReachedHintOnFocusedPane() }
                    openInFocusedPane(existing.id)
                }
            }
            return
        }
        if let refusal = remoteAttachRefusal(machineId: remote.machineId, machineName: remote.machineName) {
            remoteAttachError = RemoteNotice(message: refusal)
            logger.notice("openRemoteLive: refused before attach for \(remote.machineId, privacy: .public)")
            return
        }
        attachMirrorPane(machineId: remote.machineId, machineName: remote.machineName, resumeId: remote.sessionId,
                         title: remote.row.title, project: remote.row.project,
                         open: Self.remoteLiveOpenRequest(remote.row), target: target)
    }

    /// A row with no process over there (`live` false) is resumed by the attach; a running one is only joined.
    static func remoteLiveOpenRequest(_ row: RosterSnapshot.Pane) -> MirrorOpenRequest? {
        row.live ? nil : .resume
    }

    /// Another Mac's closed session, resumed over there with no pane on its
    /// screen and attached here. `options` carries what the launcher chose, the
    /// first prompt included. A session open over there is only joined, so the prompt's text waits in the composer.
    /// False when no new pane took them, so the caller keeps the prompt.
    @discardableResult
    func openRemoteRecent(machineId: String, machineName: String, recent: MirrorRecents.Session,
                          options: NewSessionOptions? = nil, target: PaneTarget) -> Bool {
        if let existing = openSessions.first(where: {
            $0.origin.mirrorTarget?.machineId == machineId && $0.resumeId == recent.id
        }) {
            focusOrPane(existing.id, target: target)
            return false
        }
        guard refuseRemoteAttachIfUnpaired(machineId: machineId, machineName: machineName) else { return false }
        let plan = Self.remoteOpenPlan(recent: recent, options: options)
        attachMirrorPane(machineId: machineId, machineName: machineName, resumeId: recent.id,
                         title: recent.title, project: recent.project, open: plan.open, target: target,
                         composerPrefill: plan.composerPrefill)
        return true
    }

    static func remoteOpenPlan(recent: MirrorRecents.Session, options: NewSessionOptions?) -> (open: MirrorOpenRequest, composerPrefill: String?) {
        guard let options else { return (.resume, nil) }
        return recent.isOpen ? (.resume, options.promptText) : (.resumeWith(options: options), nil)
    }

    /// A new session in one of another Mac's recent folders, attached here.
    /// False when refused before attaching, so the caller keeps the prompt.
    @discardableResult
    func openRemoteFolder(machineId: String, machineName: String, path: String, options: NewSessionOptions, target: PaneTarget) -> Bool {
        guard refuseRemoteAttachIfUnpaired(machineId: machineId, machineName: machineName) else { return false }
        let name = isRemoteNoFolder(machineId: machineId, path: path) ? NoFolder.displayName : (path as NSString).lastPathComponent
        attachMirrorPane(machineId: machineId, machineName: machineName, resumeId: UUID().uuidString,
                         title: "Untitled", project: name, open: .new(cwd: path, options: options), target: target)
        return true
    }

    /// Whether `path` is that Mac's No folder, as its Recents named it.
    func isRemoteNoFolder(machineId: String, path: String) -> Bool {
        guard let noFolder = remoteRecents[machineId]?.noFolder else { return false }
        return (path as NSString).standardizingPath == (noFolder as NSString).standardizingPath
    }

    /// True when the attach may go ahead; otherwise records why for the sidebar banner.
    private func refuseRemoteAttachIfUnpaired(machineId: String, machineName: String) -> Bool {
        guard let refusal = remoteAttachRefusal(machineId: machineId, machineName: machineName) else { return true }
        remoteAttachError = RemoteNotice(message: refusal)
        logger.notice("remote open refused before attach for \(machineId, privacy: .public)")
        return false
    }

    /// `type_message`: submits the text in that session's pane.
    func typeIntoPane(_ message: ControlProtocol.TypeMessage) async -> TypedMessages.Outcome {
        guard let session = openSessions.first(where: { $0.daemonKey == message.key }),
              paneIndex(forSession: session.id) != nil, let webView = session.webView
        else { return .failed("the session has no pane") }
        // The page does not notice a lost connection: its `send` would end well and reach nobody.
        guard session.connection.status == .connected else { return .failed("the pane is not connected") }
        let answer: Any?
        do {
            answer = try await webView.callAsyncJavaScript(PanePromptScript.body, arguments: ["text": message.text], contentWorld: .page)
        } catch {
            logger.error("type_message: \(String(describing: error), privacy: .public)")
            return .unknown
        }
        var outcome = PanePromptScript.outcome(answer)
        if outcome == .typed, session.connection.status != .connected { outcome = .unknown }
        if outcome != .typed {
            // `error`: an extension update that moved what the script looks for shows up only here.
            logger.error("type_message: the page answered \(String(describing: answer), privacy: .public)")
        }
        return outcome
    }

    /// `show_session`: a session found by the find-session skill, in a pane of its own so the
    /// answer stays readable. Another Mac's opens as a mirror pane, and one running there is joined.
    func showSession(_ show: ControlProtocol.ShowSession) {
        logger.notice("showSession \(show.sessionId, privacy: .public) on \(show.machineId ?? "this Mac", privacy: .public)")
        if let machineId = show.machineId {
            let name = remoteRosters[machineId]?.displayName ?? machineId
            let recent = MirrorRecents.Session(id: show.sessionId, title: show.title ?? "Untitled", project: name, timestamp: Date())
            openRemoteRecent(machineId: machineId, machineName: name, recent: recent, target: .newPane)
            return
        }
        if let open = openSessions.first(where: { $0.resumeId == show.sessionId && $0.origin.mirrorTarget == nil }) {
            focusOrPane(open.id, target: .newPane)
            return
        }
        guard let directory = show.directory else {
            noteSessionFailure(title: show.title ?? "", message: "Could not find this session on this Mac.", status: -2)
            return
        }
        openNew(directory: URL(fileURLWithPath: directory, isDirectory: true), resumeId: show.sessionId,
                sessionTitle: show.title, permissionMode: CanopySettings.shared.defaultPermissionMode,
                customApi: ModelProviderStore.selectedProvider(), target: .newPane)
    }

    private func focusOrPane(_ id: OpenSession.ID, target: PaneTarget) {
        switch target {
        case .focused: select(.session(id))
        case .newPane:
            // Already in a pane is not the cap, which `openInNewPane` answers the same way.
            if paneIndex(forSession: id) == nil, !openInNewPane(id), panes.count >= Self.paneAbsoluteCap {
                showCapReachedHintOnFocusedPane()
            }
            openInFocusedPane(id)
        }
    }

    @discardableResult
    private func attachMirrorPane(machineId: String, machineName: String, resumeId: String, title: String,
                                  project: String, open: MirrorOpenRequest?, target: PaneTarget,
                                  composerPrefill: String? = nil, pendingStartTask: ConversationTabRouting.SuggestedTask? = nil) -> OpenSession? {
        guard let address = CanopySettings.shared.mirrorPeers[machineId],
              let hostPort = MirrorAccess.parseHostPort(address) else { return nil }
        let session = OpenSession(
            origin: .mirror(machineId: machineId, host: hostPort.host, port: hostPort.port),
            resumeId: resumeId,
            title: title,
            project: project,
            status: .spawning,
            resumeIdIsExistingTranscript: true
        )
        session.statusBar.mirrorMachine = machineName
        session.pendingMirrorOpen = open
        // Before the pane mounts: its page is built from the prefill, and
        // `pendingStartTask` has to be waiting when that page's `init` arrives.
        session.composerPrefill = composerPrefill
        session.pendingStartTask = pendingStartTask
        openSessions.append(session)
        focusOrPane(session.id, target: target)
        logger.notice("attachMirrorPane: attaching \(resumeId, privacy: .public) on \(machineId, privacy: .public) open=\(open.map { $0.wire["kind"] as? String ?? "?" } ?? "nil", privacy: .public)")
        return session
    }

    /// Other Macs' closed sessions and recent folders, by machine id, as their
    /// servers last answered `list_recents`. Absent until fetched.
    var remoteRecents: [String: MirrorRecents] = [:]
    /// Why the last fetch for a machine failed; cleared by a success.
    var remoteRecentsError: [String: String] = [:]
    private var remoteRecentsInFlight: Set<String> = []

    /// Ask a paired Mac for its Recents. A no-op while one is in flight;
    /// without a usable pairing it records why instead.
    func refreshRemoteRecents(machineId: String) {
        guard !remoteRecentsInFlight.contains(machineId) else { return }
        guard let address = CanopySettings.shared.mirrorPeers[machineId],
              let hostPort = MirrorAccess.parseHostPort(address),
              let token = MirrorAccess.peerToken(machineId: machineId) else {
            remoteRecentsError[machineId] = Self.remoteRecentsUnpaired
            return
        }
        remoteRecentsInFlight.insert(machineId)
        MirrorRecentsClient.fetch(host: hostPort.host, port: hostPort.port, token: token) { [weak self] result in
            guard let self else { return }
            self.remoteRecentsInFlight.remove(machineId)
            switch result {
            case .success(let recents):
                self.remoteRecents[machineId] = recents
                self.remoteRecentsError[machineId] = nil
            case .failure(let failure):
                self.remoteRecentsError[machineId] = Self.remoteRecentsMessage(failure)
            }
        }
    }

    /// The sessions in one folder on another Mac, newest first, or why they could not be read.
    /// Not cached: Continue must see the session that closed a moment ago.
    func remoteFolderSessions(machineId: String, path: String) async -> Result<[MirrorRecents.Session], RemoteFolderSessionsError> {
        guard let address = CanopySettings.shared.mirrorPeers[machineId],
              let hostPort = MirrorAccess.parseHostPort(address),
              let token = MirrorAccess.peerToken(machineId: machineId) else {
            return .failure(RemoteFolderSessionsError(message: Self.remoteRecentsUnpaired, offersSettings: true))
        }
        return await withCheckedContinuation { continuation in
            MirrorRecentsClient.fetch(host: hostPort.host, port: hostPort.port, token: token, cwd: path) { result in
                continuation.resume(returning: Self.folderSessions(from: result, path: path))
            }
        }
    }

    static func folderSessions(from result: Result<MirrorRecents, MirrorRecentsClient.Failure>,
                               path: String) -> Result<[MirrorRecents.Session], RemoteFolderSessionsError> {
        switch result {
        case .success(let recents):
            recents.sessions(in: path).map { .success($0) } ?? .failure(RemoteFolderSessionsError(message: remoteRecentsOutdated))
        case .failure(let failure):
            .failure(RemoteFolderSessionsError(message: remoteRecentsMessage(failure), offersSettings: failure == .refused("unauthorized")))
        }
    }

    struct RemoteFolderSessionsError: Error, Equatable {
        let message: String
        var offersSettings = false
    }

    private static let remoteRecentsUnpaired = "Paste its connection in Settings › Remote first"
    private static let remoteRecentsOutdated = "Update Canopy on that Mac first"

    private static func remoteRecentsMessage(_ failure: MirrorRecentsClient.Failure) -> String {
        switch failure {
        case .refused("unauthorized"): "Password rejected"
        // A server that predates `list_recents`.
        case .refused("expected attach"): remoteRecentsOutdated
        case .refused(let message): message
        case .unreachable: "Not reachable (is its live mirror on?)"
        }
    }

    /// Feeds a mirror session's activity from its home Mac's roster: a mirror
    /// has no shim, so nothing else writes these.
    /// A session missing from the snapshot is reported idle: it has ended on its home Mac.
    func noteRemoteState(machineId: String, snapshot: RosterSnapshot) {
        for session in openSessions where session.origin.mirrorTarget?.machineId == machineId {
            guard let pane = snapshot.panes.first(where: {
                ($0.resumeId ?? $0.sessionId) == session.resumeId || $0.sessionId == session.mirrorHostSessionId
            }) else {
                session.isThinking = false
                session.isAsking = false
                session.isWaiting = false
                if !session.jobs.isEmpty { session.jobs = [] }
                if session.mirrorPeerName != nil { session.mirrorPeerName = nil }
                continue
            }
            let activity = RosterSnapshot.activity(fromWireState: pane.state)
            session.isThinking = activity == .working
            session.isAsking = activity == .asking
            session.isWaiting = activity == .background
            session.statusBar.model = pane.model
            // The job and peer name live on the Mac that runs the CLI; a mirror has only these.
            let fresh = !RemoteRosterWatcher.isStale(snapshot, now: remoteClock)
            if (fresh ? pane.allJobs : []) != session.jobs { session.jobs = fresh ? pane.allJobs : [] }
            if (fresh ? pane.peerName : nil) != session.mirrorPeerName { session.mirrorPeerName = fresh ? pane.peerName : nil }
            // A new session started from here carries a placeholder id until
            // the origin's CLI names it; follow the origin so Retry re-attaches.
            if let resumeId = pane.resumeId, resumeId != session.resumeId, pane.sessionId == session.mirrorHostSessionId {
                session.resumeId = resumeId
            }
            if !pane.title.isEmpty, pane.title != session.title { session.title = pane.title }
            // Follows the origin's label, which a move or a branch switch there changes.
            if !pane.project.isEmpty, pane.project != session.project { session.project = pane.project }
        }
    }

    /// Maps local jsonl session id → cloud session id it was teleported from.
    /// Used by `visibleRows` to drop already-teleported cloud rows.
    private(set) var teleportedFromMap: [String: String] = [:]

    /// Filter applied to `visibleRows`. Persists across launches.
    var filter: SidebarFilter = SessionStorePersistence.loadFilter() {
        didSet { SessionStorePersistence.saveFilter(filter) }
    }

    /// How closed sidebar rows are grouped. Persists across launches.
    var groupingMode: GroupingMode = SessionStorePersistence.loadGroupingMode() {
        didSet { SessionStorePersistence.saveGroupingMode(groupingMode) }
    }

    /// Resume id of the session that was active at last quit. The sidebar
    /// uses this to highlight that row on cold launch (the user can click to
    /// reopen). This is the ORDINARY launch path, where nothing auto-spawns
    /// and reopening is one click away. A Save-and-Quit launch is the other
    /// path and does spawn — see `makeRestored()`.
    var lastActiveResumeId: String? = SessionStorePersistence.loadLastActiveResumeId()

    /// Sidebar-hidden session ids. Closed local rows whose JSONL id is in
    /// this set are filtered out of `visibleRows`; cloud rows with id in
    /// the set are also hidden. Persists across launches.
    private(set) var hiddenIds: Set<String> = SessionStorePersistence.loadHiddenIds() {
        didSet { closedLocalMatches = nil }
    }

    /// True when the sidebar UI is currently visible. Cloud polling is paused
    /// otherwise. Set by the Sidebar view from `.task` / `.onDisappear`.
    var isSidebarVisible: Bool = false

    /// The session the rename sheet is currently editing, or nil when no sheet
    /// is up. Presenting from the store rather than from a row's own view is
    /// what lets two entry points — the sidebar's context menu and a
    /// double-click on a pane header — open the same sheet.
    /// `private(set)`: the two constructors below are the only vetted way in,
    /// and they are where the "cloud and launcher rows cannot be renamed" rule
    /// lives. A plain `var` let any code in the module present the sheet for a
    /// row those constructors reject.
    private(set) var renameTarget: RenameTarget?

    /// A session the user may rename, addressed by its `SessionTitleStore` key.
    ///
    /// `openSessionId` is separate from `sessionId` and both are needed: the
    /// store is keyed by the CLI's session id, while the live title the
    /// sidebar and pane header render lives on an `OpenSession` identified by
    /// a per-process UUID. A closed row has a `sessionId` and no
    /// `openSessionId`.
    struct RenameTarget: Identifiable, Equatable {
        /// `SessionTitleStore` key — the CLI session id, not `OpenSession.ID`.
        let sessionId: String
        /// The live session to update in place, when this row has one.
        let openSessionId: OpenSession.ID?
        let currentTitle: String

        var id: String { sessionId }
    }

    /// Open the rename sheet for a sidebar row, if that row is renameable.
    ///
    /// Cloud and launcher rows are not: a launcher stands for no session at
    /// all, and a cloud row's title belongs to the server rather than to
    /// `SessionTitleStore`. The id SHAPE is not the reason — nothing here
    /// establishes what a cloud id looks like, and `save` reports a rejected
    /// write anyway.
    func beginRename(row: SidebarRow) {
        switch row {
        case .open(let session):
            guard session.origin.mirrorTarget == nil else { return }
            renameTarget = RenameTarget(
                sessionId: session.resumeId,
                openSessionId: session.id,
                currentTitle: session.title
            )
        case .closedLocal(let entry):
            // `SessionEntry.id` IS the CLI session id — it is built from the
            // JSONL's filename, which is that id.
            renameTarget = RenameTarget(
                sessionId: entry.id,
                openSessionId: nil,
                currentTitle: entry.title
            )
        case .closedCloud, .launcher, .remoteLive:
            break
        }
    }

    /// Open the rename sheet for whatever session occupies a pane.
    /// A launcher pane has no session to name, so this is a no-op there.
    /// Returns whether a sheet was actually opened.
    ///
    /// The caller is an NSEvent monitor that consumes the click, and consuming
    /// one that opened nothing is worse than not handling it: on a launcher
    /// pane the double-click would neither rename nor let the window zoom, a
    /// completely dead gesture with nothing to explain it.
    @discardableResult
    func beginRenameForPane(at index: Int) -> Bool {
        guard panes.indices.contains(index),
              case .session(let openId) = panes[index].content,
              let session = openSessions.first(where: { $0.id == openId })
        else { return false }
        guard session.origin.mirrorTarget == nil else { return false }
        renameTarget = RenameTarget(
            sessionId: session.resumeId,
            openSessionId: session.id,
            currentTitle: session.title
        )
        return true
    }

    /// Apply a manual rename and close the sheet.
    ///
    /// The title is marked user-owned, which is what stops
    /// `SessionTitleGenerator` from overwriting it: generation now runs several
    /// times per session, so without the mark a name typed here would be
    /// replaced a few turns later and again on the next launch.
    ///
    /// An empty or unchanged title just dismisses — treating empty as "revert
    /// to automatic" would make the destructive reading of a stray Return the
    /// silent one.
    func commitRename(_ target: RenameTarget, to newTitle: String) {
        defer { renameTarget = nil }
        // Truncated to the one title length the app uses anywhere. The sheet
        // imposes no limit, and every automatic writer already truncates, so
        // skipping it here would let a rename be the one title that renders
        // long — until the next launch shortened it behind the user's back.
        let trimmed = ShimProcess.truncatedTitle(
            newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !trimmed.isEmpty, trimmed != target.currentTitle else { return }

        let session = target.openSessionId.flatMap { openId in
            openSessions.first(where: { $0.id == openId })
        }
        if let session, session.isDaemonHosted, let control = daemonControl {
            var params = Self.daemonRefParams(session)
            params["title"] = trimmed
            Task { [weak self] in
                if case .failure(let failure) = await control.request("rename_session", params) {
                    logger.error("rename_session failed: \(String(describing: failure), privacy: .public)")
                    // The daemon's next session list puts its title back, so say why.
                    self?.noteSessionFailure(title: trimmed, message: "Could not rename the session (\(failure)).", status: -2)
                }
            }
        }
        // The live session's id, not the one captured when the sheet opened.
        // `OpenSession.resumeId` is a `var`: a launcher-born session starts on
        // a placeholder UUID that `backfillResumeId` replaces the moment the
        // CLI reports its real one, and that can happen while the sheet is up.
        // Committing against the captured value then writes under a dead id —
        // and the failure is asymmetric, which is what makes it nasty: the
        // TITLE self-heals, because the `rename_tab` path re-saves it under the
        // real id, but with `userOwned: false`. So the name survives and the
        // mark does not, and automatic generation takes the session back a few
        // turns into the NEXT launch.
        let storeId = session?.resumeId ?? target.sessionId

        guard SessionTitleStore.save(title: trimmed, forSessionId: storeId, userOwned: true) else {
            // Three causes now, not one: a non-UUID id, a stored blob that did
            // not decode, or an encode failure. An earlier version of this
            // comment named only the first, and then asserted it in the log —
            // so a user renaming while the store was unreadable got a silent
            // no-op explained by a diagnosis that was provably wrong.
            // Nothing was persisted, so the UI is left alone rather than
            // showing a rename that would vanish at the next launch.
            logger.warning("Rename not persisted (bad id, or the stored titles could not be read or written)")
            return
        }

        if let session {
            session.title = trimmed
            // The live shim decides on every prompt whether to regenerate a
            // title, so it has to be told directly — persisting the mark alone
            // would only take effect on the next launch.
            session.shim?.noteUserRenamed(trimmed)
        } else {
            // Only closed rows need this: they read their label from
            // `SessionTitleStore` when `ClaudeSessionHistory` loads them, while
            // an open row was just updated in place above. Reloading anyway
            // re-parses JSONL headers for nothing, up to
            // `ClaudeSessionHistory.maxSessionsToScan` of them.
            Task { await refreshRecents() }
        }
    }

    func cancelRename() {
        renameTarget = nil
    }

    /// Background polling task for cloud session refresh. Lives while the
    /// sidebar is visible.
    private var cloudPollTask: Task<Void, Never>?
    private let cloudPollInterval: Duration = .seconds(30)

    /// Recompute each pane's preferredWidth so it equals the pane's current
    /// on-screen visual width. Manual window resizes never touch the
    /// weights (WeightedPaneLayout scales visually from the bounds), so
    /// the stored weights drift from the on-screen pt widths. Call this
    /// before ANY consumer that treats preferredWidth as absolute pt:
    /// pane-list mutation (append / close / auto-close, whose sizer sums
    /// the weights into a window width) and divider-drag start (whose
    /// pt delta is applied directly to the weights).
    func normalizePaneWeightsToVisualWidths() {
        guard !panes.isEmpty else { return }
        guard let window = NSApp.windows.first(where: { $0.isVisible && isCanopyWindow($0) })
                          ?? NSApp.windows.first(where: { isCanopyWindow($0) }) else { return }
        let sidebarW = PaneWindowSizer.measuredSidebarWidthTrustingCollapse(in: window)
        let detailW = max(0, window.frame.width - sidebarW)
        let visualWidths = PaneLayoutMetrics.paneWidths(
            detailWidth: detailW,
            weights: panes.map(\.preferredWidth),
            dividerWidth: Self.paneDividerWidth,
            minimumWidth: Self.paneMinDragWidth
        )
        for i in panes.indices where i < visualWidths.count {
            let w = visualWidths[i]
            if w > 0 {
                panes[i].preferredWidth = w
            }
        }
    }

    private func schedulePaneResize() {
        let paneWidths = panes.map { Int($0.preferredWidth) }
        logger.info("[Pane] schedulePaneResize called: panes=\(paneWidths) focused=\(self.focusedPaneIndex)")
        // Run the sizer synchronously in the same runloop tick as the pane
        // mutation. Any debounced Task.sleep would let SwiftUI reflow the
        // detail column *before* the window grew, and the first pane
        // would visibly shrink to half its width (and its embedded
        // WKWebView's scroll position would drift) before snapping back
        // once the sizer expanded the window.
        PaneWindowSizer.applyForCurrentPanes(store: self)
    }

    /// Surface the cap-reached hint on the focused session's status
    /// bar. Called by openNew / openCloud / Sidebar when a `.newPane`
    /// request hits the absolute cap. The text interpolates
    /// `paneAbsoluteCap` rather than spelling the number, because it is a
    /// user-facing string: a literal here silently starts lying the moment
    /// the cap moves, and nothing in the build or the probe would notice. Launcher-focused panes have no
    /// status bar, so the hint is logged and dropped.
    func showCapReachedHintOnFocusedPane() {
        guard let focused = focusedPane else { return }
        if case .session(let id) = focused.content,
           let session = openSessions.first(where: { $0.id == id }) {
            session.statusBar.showHint("Maximum \(Self.paneAbsoluteCap) panes")
            return
        }
        // Launcher-focused case: no session status bar to display on; hint is lost.
        // Log so it's diagnosable.
        logger.info("showCapReachedHint: panes at cap; focused pane is launcher; hint dropped")
    }

    /// Sorted, de-duplicated, filtered rows the sidebar should render, capped
    /// while searching (`searchClosedRowLimit`).
    var visibleRows: [SidebarRow] { visibleRowsCounted.rows }

    /// While searching, closed local rows past this many (newest first) are left
    /// out: the List's per-keystroke diff grows with the row count.
    static let searchClosedRowLimit = 100

    /// `visibleRows`, plus how many closed local rows `searchClosedRowLimit` left out.
    var visibleRowsCounted: (rows: [SidebarRow], overflow: Int) {
        // Drop any closed local row whose JSONL id is also currently open —
        // the open row is the live representation; showing the recents copy
        // would be a duplicate.
        let openResumeIds = Set(openSessions.map(\.resumeId))
        let terms = SessionSearch.terms(searchText)
        let recentRows = closedLocalMatching(terms)
            .filter { !openResumeIds.contains($0.id) }
            .map(SidebarRow.closedLocal)
        let cloudRows = cloud
            .filter { $0.kind == .web && !hiddenIds.contains($0.id) }
            .map(SidebarRow.closedCloud)
        let allRows: [SidebarRow] =
            openSessions.map(SidebarRow.open) + recentRows + cloudRows
        let deduped = SidebarRow.deduped(allRows, teleportedFromMap: teleportedFromMap)
        // Closed local rows were matched in `closedLocalMatching`.
        let sorted = SidebarRow.sorted(terms.isEmpty ? deduped : deduped.filter {
            if case .closedLocal = $0 { return true }
            return SessionSearch.matches(terms, $0)
        })
        // Launcher rows are added AFTER dedup / sort / filter, never before.
        // They stand for a live pane, and a pane the filter can hide would put
        // the row-order-is-the-pane-strip correspondence back where it started.
        var shown = filter.apply(to: sorted)
        var overflow = 0
        if !terms.isEmpty {
            // Closed local rows are newest first in `sorted`; keep the first ones.
            var seen = 0
            var capped: [SidebarRow] = []
            for row in shown {
                if case .closedLocal = row {
                    seen += 1
                    if seen > Self.searchClosedRowLimit { continue }
                }
                capped.append(row)
            }
            shown = capped
            overflow = max(0, seen - Self.searchClosedRowLimit)
        }
        return (Self.interleavingLaunchers(into: shown, panes: panes), overflow)
    }

    /// True when the active selection points at an open session.
    var activeSession: OpenSession? {
        if case .session(let id) = selection {
            return openSessions.first { $0.id == id }
        }
        return nil
    }

    /// All distinct project labels across the un-filtered row set — used to
    /// populate the Project picker in the filter popover.
    var allProjects: [String] {
        let unfiltered: [SidebarRow] =
            openSessions.map(SidebarRow.open)
            + recents.map(SidebarRow.closedLocal)
            + cloud.filter { $0.kind == .web }.map(SidebarRow.closedCloud)
        return SidebarFilter.projects(in: unfiltered)
    }

    init() {
        Self.shared = self
        worktreeRemovalObserver = NotificationCenter.default.addObserver(
            forName: ShimProcess.worktreeRemovedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let shim = note.object as? ShimProcess,
                  let checkout = note.userInfo?[ShimProcess.checkoutKey] as? URL else { return }
            MainActor.assumeIsolated { self?.moveToCheckout(shim: shim, checkout: checkout) }
        }
        sessionMoveObserver = NotificationCenter.default.addObserver(
            forName: ShimProcess.sessionMovedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let shim = note.object as? ShimProcess,
                  let directory = note.userInfo?[ShimProcess.movedToKey] as? URL else { return }
            MainActor.assumeIsolated { self?.noteMove(shim: shim, to: directory) }
        }
        sessionMoveRestartObserver = NotificationCenter.default.addObserver(
            forName: ShimProcess.sessionMoveRestartNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let shim = note.object as? ShimProcess else { return }
            MainActor.assumeIsolated { self?.restartAfterMove(shim: shim) }
        }
    }

    @ObservationIgnored private var worktreeRemovalObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var sessionMoveObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var sessionMoveRestartObserver: (any NSObjectProtocol)?

    /// Whether the GUI should take the daemon's new cwd when no move was counted: only the
    /// `moveToCheckout` case, a folder that is gone replaced by one that exists.
    /// Any other difference — a path spelled two ways — must not restart a pane.
    nonisolated static func followsCheckoutMove(
        current: URL, rowCwd: String,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isCheckout: (String) -> Bool = { SessionStore.isMainCheckout($0) }
    ) -> Bool {
        !rowCwd.isEmpty && rowCwd != current.path && !exists(current.path) && isCheckout(rowCwd)
    }

    /// `GitWorktree.isMainCheckout` for a path string.
    nonisolated static func isMainCheckout(_ path: String) -> Bool {
        GitWorktree.isMainCheckout(URL(fileURLWithPath: path))
    }

    /// The session removed its own worktree after the canopy-bridge mod left
    /// it (`ShimProcess.checkoutAfterRemoval`): run it on in the checkout, so
    /// the extension's workspace — file search, open_file, diffs — is a folder
    /// that exists. Same resume id; the transcript is already filed there.
    /// A Mac pane re-attaches on `session_restarting`; one on an older daemon follows `session_state`.
    func moveToCheckout(shim: ShimProcess, checkout: URL) {
        guard let session = openSessions.first(where: { $0.shim === shim }),
              case .local = session.origin else {
            logger.notice("moveToCheckout: no local session owns this shim any more; not moved")
            return
        }
        guard Self.isMainCheckout(checkout.path) else {
            logger.error("moveToCheckout: the reported checkout is not a main checkout; leaving the session")
            return
        }
        logger.notice("moveToCheckout id=\(session.id.uuidString, privacy: .public)")
        session.origin = .local(checkout)
        session.project = GitWorktree.projectDisplayName(for: checkout)
        restartHere(session, caller: "moveToCheckout")
    }

    /// The CLI has moved (`ShimProcess.requestMove`). Recorded before the restart, so a
    /// restart for any reason starts in the new folder.
    func noteMove(shim: ShimProcess, to directory: URL) {
        guard let session = openSessions.first(where: { $0.shim === shim }), case .local = session.origin else {
            logger.error("noteMove: the CLI moved to \(directory.path, privacy: .public), but no local session owns its shim")
            return
        }
        logger.notice("noteMove id=\(session.id.uuidString, privacy: .public)")
        session.origin = .local(directory)
        session.project = GitWorktree.projectDisplayName(for: directory)
        session.moveCount += 1
    }

    /// Without it a webview reload hung on `Loading...` after the CLI moved (measured).
    func restartAfterMove(shim: ShimProcess) {
        guard let session = openSessions.first(where: { $0.shim === shim }) else {
            logger.error("restartAfterMove: no session owns this shim any more")
            return
        }
        if !restartHere(session, caller: "restartAfterMove") {
            SessionMove.notifyFailure(sessionTitle: session.title,
                                      reason: "It moved, but did not start again in \(session.origin.workingDirectory.lastPathComponent).")
        }
    }

    /// False when a session this process hosts did not start again.
    @discardableResult
    private func restartHere(_ session: OpenSession, caller: String) -> Bool {
        let headless = session.runsShimHere
        restartSession(session.id, notifyDaemon: false, mirrorsReattach: headless)
        guard headless, startHeadlessSession(resumeId: session.resumeId) == nil else { return true }
        logger.error("\(caller, privacy: .public): session \(session.id.uuidString, privacy: .public) did not restart")
        return false
    }

    // No deinit cleanup: SessionStore lives for the app's lifetime
    // (single instance owned by CanopyApp). Process exit cancels in-flight
    // tasks. `Sidebar.onDisappear` calls `stopCloudPolling()` for the
    // visible-vs-hidden case.

    // MARK: - Selection

    func select(_ sel: SessionSelection) {
        selection = sel
        if case .session(let id) = sel,
           let open = openSessions.first(where: { $0.id == id }) {
            // Don't bump lastActiveAt on selection: that would re-sort the
            // open block on every click, like browser tabs would never do.
            // The open block's order is fixed at insertion time (newest at
            // the bottom via `openSessions.append(_:)` in openNew /
            // openCloud — browser-tab convention).
            if let idx = paneIndex(forSession: id) {
                focusedPaneIndex = idx
            } else {
                openInFocusedPane(id)   // seeds first pane on cold launch
            }
            lastActiveResumeId = open.resumeId
            SessionStorePersistence.saveLastActiveResumeId(open.resumeId)
        }
    }

    /// Public setter for `focusedPaneIndex` (which is `private(set)`). Used by
    /// Detail's per-pane tap gesture to move focus without exposing a raw write.
    func setFocusedPaneIndex(_ idx: Int) {
        guard panes.indices.contains(idx) else { return }
        focusedPaneIndex = idx
        syncSelectionToFocusedPane()
        makeFocusedPaneKeyResponder()
    }

    /// Hand keyboard first-responder status to the focused pane's WKWebView so
    /// keystrokes land in the chat input immediately. Mouse clicks give the
    /// webview firstResponder naturally via AppKit; keyboard-driven focus
    /// changes don't, so we do it manually.
    ///
    /// This delivers nothing when the target ALREADY holds first responder —
    /// AppKit returns early without sending become/resign — so re-focusing the
    /// pane that is already focused reaches here and moves no caret. Every
    /// route through `setFocusedPaneIndex` / `moveFocus` has that hole; only
    /// the MacroPad closes it, via `focusFocusedPaneComposer()` below.
    ///
    /// Callers where this actually matters (target WKWebView is already
    /// mounted): `setFocusedPaneIndex` (Cmd+1..9, tap-to-focus),
    /// `moveFocus` (Cmd+Opt+←/→), `closePane`'s survivor, and
    /// `openInFocusedPane`'s "session already in another pane" branch.
    ///
    /// Callers where the WKWebView isn't attached yet at call time
    /// (`webView.window == nil` so the guard returns): `openInFocusedPane`'s
    /// content-swap branch and the `cycleFocusedPaneSession → openInFocusedPane`
    /// chain. `WebViewContainer.makeNSView`'s own
    /// `DispatchQueue.main.async { window.makeFirstResponder(target) }`
    /// handles those once the mount completes. Keeping the redundant call
    /// costs nothing and future-proofs against mount-timing rearrangement.
    /// Launcher panes are also skipped harmlessly.
    private func makeFocusedPaneKeyResponder(overTerminal: Bool = false) {
        guard let pane = focusedPane,
              case .session(let id) = pane.content,
              let session = openSessions.first(where: { $0.id == id }),
              let webView = session.webView,
              let window = webView.window
        else { return }
        // The pane-wide tap gesture lands here on every click, including a
        // click into this pane's own terminal drawer, which has just taken
        // first responder. Leave it there.
        if !overTerminal, let terminal = session.terminal.view, window.firstResponder === terminal { return }
        window.makeFirstResponder(webView)
    }

    /// Whether the focused pane shows a session whose folder is on this Mac,
    /// the only kind that gets a terminal drawer.
    var canToggleFocusedPaneTerminal: Bool {
        activeSession?.origin.localWorkingDirectory != nil
    }

    /// Ctrl+`: open the focused pane's terminal drawer with the keyboard in
    /// it, or hide it and hand the keyboard back to the chat.
    func toggleFocusedPaneTerminal() {
        guard let session = activeSession, let folder = session.origin.localWorkingDirectory else { return }
        session.terminal.toggle(workingDirectory: folder)
        if !session.terminal.isOpen { returnKeyboardToFocusedPane() }
    }

    /// Give the focused pane's webview the keyboard, after its terminal drawer
    /// was hidden or closed.
    func returnKeyboardToFocusedPane() {
        DispatchQueue.main.async { [weak self] in self?.makeFocusedPaneKeyResponder(overTerminal: true) }
    }

    /// Put the caret in the focused pane's chat composer, at the DOM level.
    ///
    /// `makeFocusedPaneKeyResponder()` above cannot do this on its own: AppKit
    /// returns early from `makeFirstResponder` when the target is already the
    /// first responder, so on a re-focus of the pane that already has focus
    /// nothing is sent to WebKit and the caret stays wherever it was. See
    /// `ComposerFocusScript` for the measurement.
    ///
    /// Called only from `MacroPadController.focusPane`, deliberately. A pad
    /// press is "put me in that session now" and carries no other meaning;
    /// every other route through `setFocusedPaneIndex` / `moveFocus` is pane
    /// navigation, and moving the caret for those would be a behaviour change
    /// nobody asked for. That single-caller rule is unenforced by design —
    /// this cannot be `private` because the only caller lives in another file.
    ///
    /// A launcher pane is skipped: its prompt box is a native SwiftUI field
    /// with no webview to evaluate anything in.
    func focusFocusedPaneComposer() {
        guard let pane = focusedPane,
              case .session(let id) = pane.content,
              let webView = openSessions.first(where: { $0.id == id })?.webView
        else { return }
        webView.evaluateJavaScript(ComposerFocusScript.expression) { result, error in
            if let error {
                logger.error("focusFocusedPaneComposer JS error: \(error.localizedDescription, privacy: .public)")
                return
            }
            guard let outcome = (result as? String).flatMap(ComposerFocusScript.Outcome.init(rawValue:)) else {
                logger.notice("focusFocusedPaneComposer: unexpected result \(String(describing: result), privacy: .public)")
                return
            }
            switch outcome {
            case .focused, .alreadyFocused:
                logger.debug("focusFocusedPaneComposer: \(outcome.rawValue, privacy: .public)")
            case .noInput:
                // `notice`, not `debug`: the input failing the shape heuristic
                // is how a CC extension DOM change would surface here, and
                // from the user's chair it is indistinguishable from the pad
                // being disconnected. `info` would be ring-buffer only.
                //
                // Benign causes land here too and will write this line saying
                // nothing happened, which cuts against the background-reconcile
                // rule that such lines stay `debug`. See `Outcome.noInput` for
                // the full set; the routine one is a pending permission request
                // with an empty composer, which the extension hides outright.
                // Nothing on this side can separate them: a `.spawning` gate
                // would not cover that case, and the JS cannot report a cause
                // it would have to recognise the extension's own DOM to name.
                // Accepted at one line per pad press, because the alternative
                // is losing the regression signal entirely.
                logger.notice("focusFocusedPaneComposer: no chat input matched the shape heuristic")
            }
        }
    }

    /// Whether `id` is the session the FOCUSED pane is showing.
    ///
    /// Exists for `WebViewContainer`, whose mount-time
    /// `window.makeFirstResponder(target)` was unconditional. That was
    /// harmless while every mount belonged to the focused pane — which was
    /// true of every route that existed before `restartSession(_:)`, since a
    /// pane only ever gained content by being focused first. Restart broke the
    /// assumption: the sidebar's "Restart session" acts on a row, not on a
    /// pane, so re-mounting a NON-focused pane handed it the keyboard while
    /// `focusedPaneIndex` and the sidebar highlight stayed where they were,
    /// and the next keystroke went to a session the user was not looking at.
    /// (The pane header's copy of that menu is safe by accident of ordering —
    /// its monitor focuses the pane before the menu opens.)
    func isFocusedPaneSession(_ id: OpenSession.ID) -> Bool {
        guard let pane = focusedPane, case .session(let sid) = pane.content else { return false }
        return sid == id
    }

    /// Update selection + lastActiveResumeId from the currently focused pane's content.
    /// Called from setFocusedPaneIndex, moveFocus, openInFocusedPane,
    /// openLauncherInFocusedPane, and closePane so tap-to-focus, Cmd+Opt+arrow,
    /// Cmd+1..9, Cmd+Ctrl+1..9, Cmd+Shift+[/], and pane close all keep the
    /// sidebar highlight, activeSession, and persistence in sync.
    private func syncSelectionToFocusedPane() {
        guard let pane = focusedPane else { return }
        switch pane.content {
        case .session(let id):
            selection = .session(id)
            if let open = openSessions.first(where: { $0.id == id }) {
                lastActiveResumeId = open.resumeId
                SessionStorePersistence.saveLastActiveResumeId(open.resumeId)
            }
        case .launcher:
            selection = .launcher
        }
    }

    // MARK: - Open / close

    /// Build a brand-new (or `--resume`d) session and open it. The shim and
    /// webview are spawned lazily by SessionContainer's first render via the
    /// `boundSession` write-back path in WebViewContainer.
    @discardableResult
    func openNew(
        directory: URL,
        resumeId: String? = nil,
        sessionTitle: String? = nil,
        model: String? = nil,
        effortLevel: String? = nil,
        permissionMode: PermissionMode = .acceptEdits,
        remoteHost: String? = nil,
        customApi: ModelProvider? = nil,
        target: PaneTarget = .focused,
        initialPrompt: LaunchPrompt? = nil,
        settledTitle: String? = nil,
        fromLauncherPane launcherPane: PaneSlot.ID? = nil,
        composerPrefill: String? = nil,
        settingsOf accountSource: OpenSession? = nil,
        fromLauncher: Bool = false,
        coordinatorMode: Bool = false,
        pendingStartTask: ConversationTabRouting.SuggestedTask? = nil
    ) -> OpenSession {
        let origin: OpenSession.Origin = remoteHost.map { .remote(host: $0, path: directory) }
            ?? .local(directory)
        let title = sessionTitle ?? settledTitle ?? "Untitled"
        let project = remoteHost.map { "\($0):\(directory.lastPathComponent)" }
            ?? GitWorktree.projectDisplayName(for: directory)
        // For a brand-new session this UUID is only a placeholder; ShimProcess's
        // backfillResumeId swaps in the CLI's real session id once the
        // webview reports it via update_session_state (or rename_tab —
        // both carry sessionId through the same handler).
        //
        // What makes the placeholder harmless LOCALLY is not that the CLI
        // ignores it — a sentence that stood here and is now deleted rather
        // than corrected in place, because it is the discarded model that hid
        // this feature's bug for three rounds. The id never reaches the CLI at
        // all: the extension resolves a session off this machine's disk and
        // starts fresh when it finds nothing. A REMOTE session is the opposite
        // case, which is why the kind has to be recorded — `--resume` is handed
        // to the CLI on the other machine, and an unresolvable one exits 1.
        //
        // This is where the distinction is MINTED. The other routes that hold
        // the same information state it at their own call sites —
        // `openCloudAsync`, `backfillResumeId`, and `applyRestoreSnapshot`,
        // which carries the recorded value rather than asserting one.

        // A remote CLI signs in on the other machine, so no login is picked.
        let accountChoice = remoteHost == nil && accountSource == nil ? self.accountChoice(resuming: resumeId, customApi: customApi) : nil
        let session = OpenSession(
            origin: origin,
            resumeId: resumeId ?? UUID().uuidString,
            title: title,
            project: project,
            status: .spawning,
            permissionMode: permissionMode,
            model: model,
            effortLevel: effortLevel,
            customApi: customApi,
            claudeAccount: accountSource?.claudeAccount ?? accountChoice?.account,
            resumeIdIsExistingTranscript: resumeId != nil
        )
        // Parked on the session rather than passed to `ShimProcess`, because
        // the shim does not exist yet — `SessionContainer` spawns it lazily
        // when the pane mounts. `ShimProcess` reads and clears it once the CLI
        // announces itself.
        session.pendingInitialPrompt = initialPrompt
        session.pendingSettledTitle = settledTitle
        session.coordinatorMode = coordinatorMode
        session.accountAutoSwitch = accountSource?.accountAutoSwitch ?? accountChoice?.autoSwitch
        // A daemon resume otherwise starts with the daemon's defaults, not these.
        session.resumeKeepsOwnSettings = accountSource != nil || fromLauncher
        // Before the pane below mounts: its page is built from the prefill, and
        // `pendingStartTask` has to be waiting when that page's `init` arrives.
        session.composerPrefill = composerPrefill
        session.pendingStartTask = pendingStartTask
        // The launcher's prompt has exactly one hop left after this — a shim
        // that does not exist yet reads it once the CLI announces itself. This
        // line is what splits "the prompt never got here" from "it got here and
        // was not sent", which is otherwise indistinguishable from the outside:
        // both look like a session that opens with an empty chat. Length only,
        // never the text.
        logger.notice("openNew: initialPrompt \(initialPrompt?.text.count ?? -1, privacy: .public) chars, \(initialPrompt?.images.count ?? 0, privacy: .public) images")
        // Don't persist remote-host paths in recents (matches existing behaviour).
        if remoteHost == nil {
            RecentDirectories.add(directory)
        }
        // Append (don't insert at top): browser-tab convention — newer
        // sessions go to the bottom of the Open list, preserving the
        // muscle-memory positions of earlier-opened sessions.
        openSessions.append(session)
        // A launcher's Start can await seconds of naming and worktree checkout
        // before it gets here, and focus may have moved in the meantime — to a
        // second launcher opened while the first was still working. `.focused`
        // would then fill that one and strand the original. If that launcher
        // was closed or given other content meanwhile, it opens like a Cmd+Start.
        let remaining: PaneTarget?
        if target == .focused, let launcherPane {
            remaining = openInLauncherPane(session.id, paneId: launcherPane) ? nil : .newPane
        } else {
            remaining = target
        }
        switch remaining {
        case nil: break
        case .focused: select(.session(session.id))
        case .newPane:
            if !openInNewPane(session.id) {
                // If cap reached, hint on focused pane BEFORE the fallback overwrites content.
                if panes.count >= Self.paneAbsoluteCap {
                    showCapReachedHintOnFocusedPane()
                }
                openInFocusedPane(session.id)
            }
        }
        logger.info("openNew dir=\(directory.path, privacy: .public) resume=\(resumeId ?? "new", privacy: .public) remote=\(remoteHost ?? "local", privacy: .public)")
        return session
    }

    /// Open what a launcher's Start asked for, then reset that launcher.
    func openLaunched(_ launch: AppState, fromLauncherPane paneId: PaneSlot.ID?) {
        // Stamped by the launcher at the press: by now Cmd is long released.
        openNew(
            directory: launch.workingDirectory,
            resumeId: launch.resumeSessionId,
            sessionTitle: launch.resumeSessionTitle,
            model: launch.model,
            effortLevel: launch.effortLevel,
            permissionMode: launch.permissionMode,
            remoteHost: launch.remoteHost,
            customApi: launch.customApi,
            // nil is the empty strip's launcher; once a pane has appeared
            // during the wait, it opens like a Cmd+Start.
            target: launch.openInNewPane || (paneId == nil && !panes.isEmpty) ? .newPane : .focused,
            initialPrompt: launch.initialPrompt,
            settledTitle: launch.settledTitle,
            fromLauncherPane: paneId,
            // Continue resumes with what the launcher's chips chose, as a new session does.
            fromLauncher: true,
            coordinatorMode: launch.coordinatorMode
        )
        // A session started, so the previous failure is answered.
        lastSessionFailure = nil
        // Or the next Start from this launcher would carry this one's prompt.
        launch.backToLauncher()
    }

    /// Routes a launcher's launches here. Captures this pane's id, never the view,
    /// so a launch that lands after the launcher is gone still opens.
    func receiveLaunches(from launch: AppState, launcherPane paneId: PaneSlot.ID?) {
        launch.onLaunch = { [self] in openLaunched($0, fromLauncherPane: paneId) }
        launch.showOpenSession = { [self] in showOpenSession(resumeId: $0, prompt: $1, launcherPane: paneId) }
    }

    /// A launcher's Continue landed on a session that is already open: shows it and
    /// returns true. A second row would be a second client of the same shim, and Stop
    /// on either one ends the session under both. A prompt is not sent, since the
    /// session may be mid-turn: the launcher stays up holding it, so a session with no
    /// pane opens beside it, and with no room for that the sidebar banner explains.
    func showOpenSession(resumeId: String, prompt: LaunchPrompt?, launcherPane: PaneSlot.ID?) -> Bool {
        guard let existing = openSessions.first(where: { $0.resumeId == resumeId }) else { return false }
        let placed: Bool
        if paneIndex(forSession: existing.id) != nil {
            select(.session(existing.id))
            makeFocusedPaneKeyResponder()
            placed = true
        } else if prompt == nil, panes.isEmpty {
            openInFocusedPane(existing.id)
            placed = true
        } else if prompt == nil, let launcherPane, openInLauncherPane(existing.id, paneId: launcherPane) {
            placed = true
        } else {
            // The empty strip's launcher goes with the first pane, so there is no "beside" it.
            placed = !panes.isEmpty && openInNewPane(existing.id)
        }
        let promptNote = prompt == nil ? "" : " Your prompt was not sent."
        guard placed else {
            remoteAttachError = RemoteNotice(message: "\(existing.title) is already open, so nothing started.\(promptNote)", offersSettings: false)
            return true
        }
        existing.statusBar.showHint("Already open, so Continue came here.\(promptNote)", forSeconds: 6)
        return true
    }

    /// Where a removed worktree's session may reopen: the openable rows' folders and the recent directories.
    var rescueCandidates: [URL] { recents.filter(\.canOpen).map(\.projectDirectory) + RecentDirectories.load() }

    /// Open a closed local row by spawning a shim with --resume against the
    /// existing JSONL. If `permissionMode` is nil, falls back to the global
    /// default in `CanopySettings.defaultPermissionMode`.
    @discardableResult
    func openLocal(_ entry: SessionEntry, permissionMode: PermissionMode? = nil, target: PaneTarget = .focused) -> OpenSession? {
        // If this session is already open, honor target (focused vs new pane).
        if let existing = openSessions.first(where: { $0.resumeId == entry.id }) {
            switch target {
            case .focused:
                select(.session(existing.id))
            case .newPane:
                if !openInNewPane(existing.id) {
                    if panes.count >= Self.paneAbsoluteCap {
                        showCapReachedHintOnFocusedPane()
                    }
                    openInFocusedPane(existing.id)
                }
            }
            return existing
        }
        guard let directory = ClaudeSessionHistory.directoryToOpen(
            entry, knownCheckouts: rescueCandidates)
        else {
            // The folder is gone and the transcript could not be moved to a checkout.
            noteSessionFailure(title: entry.title, message: "Could not reopen this session: its folder is gone "
                               + "and its transcript could not be moved to the repository's main checkout.", status: -2)
            return nil
        }
        return openNew(
            directory: directory,
            resumeId: entry.id,
            sessionTitle: entry.title,
            permissionMode: permissionMode ?? CanopySettings.shared.defaultPermissionMode,
            customApi: ModelProviderStore.selectedProvider(),
            target: target
        )
    }

    /// A pane's fork or new conversation (`ConversationTabRouting`), opened in a new pane
    /// with the same folder, login and model. A fork keeps the source's permission mode,
    /// as the extension does; a new conversation starts in the default one, as it did in place.
    /// An id that is already open is shown, not opened again or retitled. A source on another
    /// Mac is asked to resume the fork, or start the new one in `hostCwd`; nil when that is unknown.
    /// A suggested task (`tab.task`) is that new conversation with the prompt submitted,
    /// not prefilled. The session launches in the default mode; the page applies the task's
    /// mode after `init`. An SSH source opens another SSH pane on the same host; its shim stays here.
    @discardableResult
    func openConversationTab(_ tab: ConversationTabRouting.NewTab, from source: OpenSession,
                             hostCwd: String? = nil) -> OpenSession? {
        let machine = source.origin.mirrorTarget?.machineId
        if let forked = tab.sessionId, let existing = openSessions.first(where: {
            $0.resumeId == forked && $0.origin.mirrorTarget?.machineId == machine
        }) {
            logger.notice("openConversationTab: \(forked, privacy: .public) is already open; showing it")
            select(.session(existing.id))
            return existing
        }
        if let machine {
            return openMirrorConversationTab(tab, from: source, machineId: machine, hostCwd: hostCwd)
        }
        let forkTitle = tab.sessionId.map { _ in Self.forkTitle(of: source.title) }
        // With no stored title the shim would retitle it from the same prompts as the source.
        if let forked = tab.sessionId, let forkTitle,
           !SessionTitleStore.save(title: forkTitle, forSessionId: forked) {
            logger.error("openConversationTab: fork title not saved; the shim may retitle it")
        }
        let session = openNew(
            directory: source.origin.workingDirectory,
            resumeId: tab.sessionId,
            sessionTitle: forkTitle,
            model: source.model,
            effortLevel: source.effortLevel,
            permissionMode: tab.sessionId == nil ? CanopySettings.shared.defaultPermissionMode : source.permissionMode,
            remoteHost: source.origin.remoteHost,
            customApi: source.customApi,
            target: .newPane,
            composerPrefill: tab.initialPrompt,
            settingsOf: source,
            pendingStartTask: tab.task
        )
        logger.notice("openConversationTab: \(tab.sessionId == nil ? "new" : "fork", privacy: .public), prefill \(tab.initialPrompt?.count ?? 0, privacy: .public) chars, task \(tab.task?.prompt.count ?? 0, privacy: .public) chars, mode \(tab.task?.permissionMode ?? "-", privacy: .public)")
        return session
    }

    /// `openConversationTab` for a pane on another Mac. That Mac's defaults apply, as when opening
    /// from its Recents: this Mac does not know the source's mode or model there.
    /// A suggested task is not in the open request: this Mac's page sends it after `init`,
    /// so an older Mac still starts the session and the prompt is an ordinary user message.
    private func openMirrorConversationTab(_ tab: ConversationTabRouting.NewTab, from source: OpenSession,
                                           machineId: String, hostCwd: String?) -> OpenSession? {
        let machineName = source.statusBar.mirrorMachine ?? machineId
        guard refuseRemoteAttachIfUnpaired(machineId: machineId, machineName: machineName) else { return nil }
        switch ConversationTabRouting.mirrorTabPlan(tab, hostCwd: hostCwd) {
        case .fork(let sessionId, let prefill):
            let title = Self.forkTitle(of: source.title)
            // The title alone, so that Mac names the row and keeps it; an older Mac resumes without it.
            return attachMirrorPane(machineId: machineId, machineName: machineName, resumeId: sessionId,
                                    title: title, project: source.project,
                                    open: .resumeWith(options: NewSessionOptions(settledTitle: title)),
                                    target: .newPane, composerPrefill: prefill)
        case .fresh(let cwd, let prefill, let task):
            return attachMirrorPane(machineId: machineId, machineName: machineName, resumeId: UUID().uuidString,
                                    title: "Untitled", project: source.project, open: .new(cwd: cwd, options: .init()),
                                    target: .newPane, composerPrefill: prefill, pendingStartTask: task)
        case nil:
            logger.error("openConversationTab: no folder known for \(machineId, privacy: .public); nothing opened")
            return nil
        }
    }

    /// `title (fork)`, once: a fork of a fork keeps one suffix.
    nonisolated static func forkTitle(of title: String) -> String {
        title.hasSuffix(" (fork)") ? title : "\(title) (fork)"
    }

    /// Options for a new headless session (control `open_session`, or an attach's `open`).
    struct HeadlessOptions {
        var model: String? = nil
        var effort: String? = nil
        var permissionMode: PermissionMode? = nil
        var initialPrompt: String? = nil
        var promptImages: [LaunchImage] = []
        var settledTitle: String? = nil
        /// Nil: this Mac's own choice (`ModelProviderStore.selectedProvider`, `accountChoice(resuming:)`).
        var provider: ModelProvider? = nil
        var account: ClaudeAccount? = nil
        var coordinator = false
        /// The row's `OpenSession.id`; nil mints one.
        var id: UUID? = nil
    }

    /// Start a session for a client that is not a pane on this Mac: an open
    /// row, a running shim, no pane.
    ///
    /// Every other shim is spawned by `WebViewContainer` when a pane mounts,
    /// which would grow this Mac's window under nobody's hand. Here the
    /// attaching mirror is the only webview, so its `init` is the one the
    /// extension sees (`ShimProcess` forwards it when there is no primary).
    /// A pane that later takes the row reuses this shim; its `init` is answered
    /// from the cache while the mirror is attached, and forwarded (closing the
    /// channel) once it has left.
    ///
    /// If the shim or its CLI dies, its mirrors are dropped and the row returns to `.dormant`.
    func startHeadlessSession(directory: URL, resumeId: String, isExistingTranscript: Bool, title: String?,
                              options: HeadlessOptions = .init()) -> ShimProcess? {
        if openSessions.contains(where: { $0.resumeId == resumeId }) {
            return startHeadlessSession(resumeId: resumeId)
        }
        let provider = options.provider ?? ModelProviderStore.selectedProvider()
        let accountChoice = options.account.map { ClaudeAccountPicker.Choice(account: $0, autoSwitch: nil) }
            ?? self.accountChoice(resuming: isExistingTranscript ? resumeId : nil, customApi: provider)
        let session = OpenSession(
            id: options.id ?? UUID(),
            origin: .local(directory),
            resumeId: resumeId,
            title: title ?? options.settledTitle ?? "Untitled",
            project: GitWorktree.projectDisplayName(for: directory),
            status: .dormant,
            permissionMode: options.permissionMode ?? CanopySettings.shared.defaultPermissionMode,
            model: options.model,
            effortLevel: options.effort,
            customApi: provider,
            claudeAccount: accountChoice.account,
            resumeIdIsExistingTranscript: isExistingTranscript
        )
        // Sent by the launch_claude intercept: a control open launches its own headless channel; an attach's open waits for the attaching webview.
        if options.initialPrompt != nil || !options.promptImages.isEmpty {
            session.pendingInitialPrompt = LaunchPrompt.make(text: options.initialPrompt ?? "", images: options.promptImages)
        }
        session.pendingSettledTitle = options.settledTitle
        session.coordinatorMode = options.coordinator
        session.runsShimHere = true
        session.accountAutoSwitch = accountChoice.autoSwitch
        openSessions.append(session)
        guard let shim = startHeadlessSession(resumeId: resumeId) else {
            // Nobody here asked for this row; a failed start must not leave it behind.
            openSessions.removeAll { $0.id == session.id }
            return nil
        }
        if !isExistingTranscript { RecentDirectories.add(directory) }
        return shim
    }

    /// Why a closed session cannot be resumed here. `code` is what the control API reports.
    enum ResumeFailure: String, Error, Equatable {
        /// Not a CLI session id (they are UUIDs); never joined into a path.
        case invalidSessionId = "invalid_session_id"
        /// No transcript for this id on this Mac.
        case noTranscript = "no_transcript"
        /// The transcript is here but its folder is gone and no checkout was found to reopen it in.
        case folderMissing = "folder_missing"

        var code: String { rawValue }
    }

    /// The folder and title a session that is not open would be resumed with: what reopening
    /// a closed row does, for the GUI (through a mirror `attach` with `open: resume`) and the
    /// control API alike. `localCwd` is a folder the caller already resolved, used when the
    /// transcript is filed under it; Recents may predate a move (a removed worktree's
    /// transcript moved to its checkout). May move a removed worktree's transcript
    /// (`directoryToOpen`). Does not look at open sessions.
    func resolveClosedSession(sessionId: String, localCwd: String?) -> Result<(directory: URL, title: String?), ResumeFailure> {
        Self.resolveClosedSession(sessionId: sessionId, localCwd: localCwd, recents: recents, knownCheckouts: rescueCandidates)
    }

    /// The store-free half, so the probe can hand it a Recents list.
    static func resolveClosedSession(sessionId: String, localCwd: String?, recents: [SessionEntry],
                                     knownCheckouts: [URL]) -> Result<(directory: URL, title: String?), ResumeFailure> {
        guard UUID(uuidString: sessionId) != nil else { return .failure(.invalidSessionId) }
        let listed = recents.first { $0.id == sessionId }
        if let localCwd, ClaudeSessionHistory.isFiled(sessionId: sessionId, under: URL(fileURLWithPath: localCwd)) {
            return .success((URL(fileURLWithPath: localCwd), listed?.title))
        }
        if let listed {
            // One Recents lists and refuses (`canOpen`) stays refused.
            guard listed.canOpen,
                  let directory = ClaudeSessionHistory.directoryToOpen(listed, knownCheckouts: knownCheckouts)
            else { return .failure(.folderMissing) }
            return .success((directory, listed.title))
        }
        // Recents is refreshed asynchronously and may not hold a session that was just
        // created, teleported or restored.
        guard let path = ClaudeSessionHistory.scanForTranscript(sessionId: sessionId) else { return .failure(.noTranscript) }
        guard let cwd = ClaudeSessionHistory.cwd(atPath: path), FileManager.default.fileExists(atPath: cwd) else {
            return .failure(.folderMissing)
        }
        return .success((URL(fileURLWithPath: cwd), SessionTitleStore.title(forSessionId: sessionId)))
    }

    /// Spawn the shim for an open row that has none (a new headless row, or
    /// a launch-restored `.dormant` one). Returns a live shim, or nil when it
    /// could not start or the row's existing shim is dead.
    func startHeadlessSession(resumeId: String) -> ShimProcess? {
        guard let session = openSessions.first(where: { $0.resumeId == resumeId }),
              session.origin.mirrorTarget == nil,
              // The daemon runs it; a second CLI here would write the same transcript.
              !session.isDaemonHosted else { return nil }
        if let shim = session.shim { return shim.isLive ? shim : nil }
        session.runsShimHere = true
        let shim = ShimProcess(
            workingDirectory: session.origin.workingDirectory,
            resumeSessionId: session.resumeId,
            model: session.model,
            effortLevel: session.effortLevel,
            permissionMode: session.permissionMode,
            sessionTitle: session.title,
            statusBarData: session.statusBar,
            remoteHost: session.origin.remoteHost,
            customApi: session.customApi,
            claudeAccount: session.claudeAccount,
            resumeIdIsExistingTranscript: session.resumeIdIsExistingTranscript
        )
        session.shim = shim
        shim.boundSession = session
        // A reason left by an earlier start or run must not be reported for this one.
        session.lastFatalError = nil
        guard shim.start() else {
            logger.error("startHeadlessSession: shim start failed for \(resumeId, privacy: .public): \(session.lastFatalError ?? "no reason", privacy: .public)")
            session.shim = nil
            return nil
        }
        session.status = .live
        logger.notice("startHeadlessSession: \(resumeId, privacy: .public) running with no pane")
        return shim
    }

    /// This Mac's daemon, once `CanopyApp` has connected to it.
    var daemonControl: ControlClient?

    /// Slack threads bound to sessions, by the key the binding names (resume id, or an older
    /// binding's daemon key), prefixed with the Mac for a mirror's (`slackCacheKey`). Drives the pane
    /// header's Slack chip; `refreshSlackThreads()` fills it.
    var slackThreadsBySessionKey: [String: [URL]] = [:]
    var slackThreadRefreshStarted = false

    /// Whether `stopSession` ends the session for every client, rather than only closing it here.
    /// A mirror only once attached: before that its id over there is unknown, and a stop would miss it.
    static func canStop(_ session: OpenSession) -> Bool {
        session.isDaemonHosted || (session.origin.mirrorTarget != nil && session.mirrorHostSessionId != nil)
    }

    /// Sidebar rows under another Mac with a stop in flight, by `RemoteLiveSession.sessionId`.
    var stoppingRemoteIds: Set<String> = []

    /// Stops a daemon session, or a mirror on its own Mac, for every client, then drops its row.
    /// While it waits the pane shows `.stopping`; a second Stop meanwhile is ignored.
    func stopSession(_ id: OpenSession.ID) {
        guard let session = openSessions.first(where: { $0.id == id }), !session.isStopping else { return }
        if let target = session.origin.mirrorTarget {
            stopMirrorSession(session, machineId: target.machineId)
            return
        }
        guard session.isDaemonHosted else {
            closeSession(id, keepingFailure: false, removeRow: true)
            return
        }
        guard let control = daemonControl else {
            noteSessionFailure(title: session.title, message: "Could not stop the session: this Mac's session service is not connected.", status: -2)
            return
        }
        let restore = beginStopping(session)
        Task { [weak self] in
            // The row goes only once the daemon has stopped it; otherwise the next push would bring it back.
            switch await control.request("stop_session", Self.daemonRefParams(session)) {
            case .success, .failure(.refused("no such session")):  // already gone there
                self?.finishStop(session, stopped: true, restore: restore)
            case .failure(let failure):
                logger.error("stop_session failed: \(String(describing: failure), privacy: .public)")
                self?.finishStop(session, stopped: false, restore: restore)
                self?.noteSessionFailure(title: session.title, message: "Could not stop the session (\(failure)).", status: -2)
            }
        }
    }

    /// Marks a stop in flight and returns the connection status to put back if it fails.
    private func beginStopping(_ session: OpenSession) -> ConnectionStatus {
        let before = session.connection.status
        session.isStopping = true
        session.connection.status = .stopping
        return before
    }

    /// Drops the row on a stop, or puts the pane back as it was and replays any drop held meanwhile.
    private func finishStop(_ session: OpenSession, stopped: Bool, restore: ConnectionStatus) {
        if stopped {
            session.dropHeldByStop = nil  // it captures the session
            closeSession(session.id, keepingFailure: false, removeRow: true)
            return
        }
        session.isStopping = false
        // A restart wait ended when `.stopping` replaced it, so that one comes back with Retry.
        if session.connection.status == .stopping {
            if case .awaitingRestart = restore { session.connection.status = .reconnectFailed } else { session.connection.status = restore }
        }
        session.dropHeldByStop?()
        session.dropHeldByStop = nil
    }

    /// Stops another Mac's session on that Mac, for every client, then drops the row here.
    /// Same shape as the daemon branch: the pane's drop is held until the stop answers.
    private func stopMirrorSession(_ session: OpenSession, machineId: String) {
        let machineName = session.statusBar.mirrorMachine ?? remoteRosters[machineId]?.displayName ?? machineId
        let key = session.mirrorHostSessionId
        let resumeId = session.resumeId
        let restore = beginStopping(session)
        logger.notice("stopMirrorSession: \(resumeId, privacy: .public) on \(machineId, privacy: .public)")
        Task { [weak self] in
            let failure = await Self.stopOnPeer(machineId: machineId, machineName: machineName, key: key, resumeId: resumeId)
            self?.finishStop(session, stopped: failure == nil, restore: restore)
            // The sidebar banner, not the launcher's: the pane is still up, so no launcher shows.
            if let failure { self?.remoteAttachError = RemoteNotice(message: "Could not stop \(session.title). \(failure)") }
        }
    }

    /// Stops a session listed under another Mac in the sidebar. One attached here goes
    /// through `stopSession`, so its pane reads the drop as the stop it asked for.
    func stopRemoteLive(_ remote: RemoteLiveSession) {
        if let attached = openSessions.first(where: {
            $0.origin.mirrorTarget?.machineId == remote.machineId
                && ($0.resumeId == remote.sessionId || $0.mirrorHostSessionId == remote.row.sessionId)
        }) {
            stopSession(attached.id)
            return
        }
        guard stoppingRemoteIds.insert(remote.sessionId).inserted else { return }
        logger.notice("stopRemoteLive: \(remote.sessionId, privacy: .public) on \(remote.machineId, privacy: .public)")
        Task { [weak self] in
            let failure = await Self.stopOnPeer(machineId: remote.machineId, machineName: remote.machineName,
                                                key: remote.row.sessionId, resumeId: remote.sessionId)
            // On success the id stays: the row goes when that Mac's roster stops listing it.
            guard let failure else { return }
            self?.stoppingRemoteIds.remove(remote.sessionId)
            self?.remoteAttachError = RemoteNotice(message: "Could not stop the session. \(failure)")
        }
    }

    /// Sends `stop_session` to another Mac. Nil when it stopped, else why not, for the banner.
    /// A lost answer is not a failure: that Mac is asked whether the session is still open.
    private static func stopOnPeer(machineId: String, machineName: String, key: String?, resumeId: String) async -> String? {
        var params: [String: Any] = ["sessionId": resumeId]
        if let key { params["key"] = key }
        let failure: PeerControl.Failure
        switch await PeerControl.request(machineId: machineId, "stop_session", params) {
        case .success, .failure(.refused("no such session")): return nil  // already gone there
        case .failure(let f): failure = f
        }
        logger.error("stop_session on \(machineId, privacy: .public) failed: \(String(describing: failure), privacy: .public)")
        guard failure == .timedOut || failure == .disconnected else { return failure.message(machineName: machineName) }
        switch await PeerControl.request(machineId: machineId, "list_sessions", ["scope": "open", "limit": 1000]) {
        case .success(let result):
            let rows = (result["sessions"] as? [[String: Any]] ?? []).compactMap(ControlProtocol.SessionRow.init(wire:))
            let stillOpen = rows.contains { ($0.key != nil && $0.key == key) || $0.resumeId == resumeId }
            logger.notice("stop_session on \(machineId, privacy: .public): answer lost, session \(stillOpen ? "still open" : "gone", privacy: .public)")
            return stillOpen ? "It is still running on \(machineName)." : nil
        case .failure:
            return "\(machineName) did not confirm the stop, so it may still be running."
        }
    }

    /// How a control request names a daemon session: its key, and its resumeId for a daemon that restarted.
    static func daemonRefParams(_ session: OpenSession) -> [String: Any] {
        var params: [String: Any] = ["sessionId": session.resumeId]
        if let key = session.daemonKey { params["key"] = key }
        return params
    }

    /// Lets go of a daemon session's pane: the daemon keeps running it and the row stays in Open.
    func detachDaemonSession(_ session: OpenSession) {
        session.mirrorBridge?.close()
        session.mirrorBridge = nil
        session.webView = nil
        session.status = .dormant
        // The attach path does not clear it, so the failure overlay would cover a healthy pane.
        if session.connection.status == .reconnectFailed { session.connection.status = .connected }
    }

    /// Brings the open local sessions in line with the daemon's list.
    func applyDaemonSessions(_ rows: [ControlProtocol.SessionRow], complete: Bool = true,
                             reaped: [ControlProtocol.SessionRow] = []) {
        let paned = Set(panes.compactMap { pane -> OpenSession.ID? in
            if case .session(let id) = pane.content { return id }
            return nil
        })
        let local = openSessions.filter(\.isDaemonHosted)
        let plan = DaemonSessionSync.plan(rows: rows, local: local.map {
            .init(id: $0.id, key: $0.daemonKey, resumeId: $0.resumeId, isPaned: paned.contains($0.id))
        }, complete: complete, reaped: reaped)
        for update in plan.updates {
            guard let session = openSessions.first(where: { $0.id == update.id }) else { continue }
            let row = update.row
            session.daemonKey = row.key
            if row.resumeId != session.resumeId {
                session.resumeId = row.resumeId
                session.resumeIdIsExistingTranscript = true
            }
            if !row.title.isEmpty, row.title != session.title { session.title = row.title }
            let account = row.accountId.flatMap { ClaudeAccountStore.account(id: $0) }
            if account?.id != session.claudeAccount?.id { session.claudeAccount = account }
            let activity = RosterSnapshot.activity(fromWireState: row.state)
            session.isThinking = activity == .working
            session.isAsking = activity == .asking
            session.isWaiting = activity == .background
            if row.attentionLine != session.attentionLine { session.attentionLine = row.attentionLine }
            if row.backgroundTasks != session.backgroundTaskCount { session.backgroundTaskCount = row.backgroundTasks }
            if row.jobs != session.jobs { session.jobs = row.jobs }
            if row.todo != session.todo { session.todo = row.todo }
            session.applyDaemonActivitySince(row.stateSince)
            if !row.model.isEmpty { session.statusBar.model = row.model }
            if let mode = PermissionMode(rawValue: row.permissionMode), mode != session.permissionMode {
                session.permissionMode = mode
            }
            // A new daemon counts from 0 again, so only a rise is a move.
            let moved = row.moveCount > session.moveCount
            if row.moveCount != session.moveCount { session.moveCount = row.moveCount }
            if case .local(let dir) = session.origin,
               moved ? !row.cwd.isEmpty && row.cwd != dir.path : Self.followsCheckoutMove(current: dir, rowCwd: row.cwd) {
                logger.notice("applyDaemonSessions: following the session to \(moved ? "its new folder" : "its checkout", privacy: .public)")
                session.origin = .local(URL(fileURLWithPath: row.cwd))
                session.project = row.project
                // An announcing daemon's `session_restarting` re-attaches a live pane; a dropped one has no bridge to hear it.
                if paned.contains(session.id),
                   !session.hostAnnouncesSessionRestarts || session.connection.status == .reconnectFailed {
                    restartSession(session.id, notifyDaemon: false)
                }
            }
        }
        func addDormant(_ row: ControlProtocol.SessionRow, key: String?) {
            let session = OpenSession(origin: .local(URL(fileURLWithPath: row.cwd)), resumeId: row.resumeId,
                                      title: row.title.isEmpty ? "Untitled" : row.title, project: row.project,
                                      status: .dormant,
                                      permissionMode: PermissionMode(rawValue: row.permissionMode) ?? CanopySettings.shared.defaultPermissionMode,
                                      model: row.model.isEmpty ? nil : row.model,
                                      claudeAccount: row.accountId.flatMap { ClaudeAccountStore.account(id: $0) },
                                      resumeIdIsExistingTranscript: true)
            session.daemonKey = key
            session.moveCount = row.moveCount
            if key != nil {
                let activity = RosterSnapshot.activity(fromWireState: row.state)
                session.isThinking = activity == .working
                session.isAsking = activity == .asking
                session.isWaiting = activity == .background
                session.attentionLine = row.attentionLine
                session.backgroundTaskCount = row.backgroundTasks
                session.jobs = row.jobs
                session.todo = row.todo
                session.applyDaemonActivitySince(row.stateSince)
            }
            openSessions.append(session)
        }
        for row in plan.adds {
            guard let key = row.key else { continue }
            addDormant(row, key: key)
        }
        // Stopped by the reaper or a daemon exit: the row stays, with no key, and a click resumes it.
        for update in plan.stopped {
            guard let session = openSessions.first(where: { $0.id == update.id }) else { continue }
            // Every push repeats the reaped rows; an assignment wakes observers even when equal.
            let settled = session.status == .dormant && session.daemonKey == nil && session.resumeIdIsExistingTranscript
                && session.resumeId == update.row.resumeId && !session.isThinking && !session.isAsking && !session.isWaiting
                && session.backgroundTaskCount == 0 && session.attentionLine == nil && session.daemonActivitySince == nil
            guard !settled else { continue }
            if session.status != .dormant { detachDaemonSession(session) }
            session.daemonKey = nil
            session.resumeId = update.row.resumeId
            session.resumeIdIsExistingTranscript = true
            session.isThinking = false
            session.isAsking = false
            session.isWaiting = false
            session.backgroundTaskCount = 0
            session.attentionLine = nil
            session.jobs = []
            session.todo = nil
            session.daemonActivitySince = nil
        }
        for row in plan.stoppedAdds where !row.cwd.isEmpty && !openSessions.contains(where: { $0.resumeId == row.resumeId }) {
            addDormant(row, key: nil)
        }
        for id in plan.removes {
            // Stopped elsewhere (another client, canopyctl): there is nothing left to attach to.
            closeSession(id, keepingFailure: false, removeRow: true)
        }
    }

    /// The open session a control request names; the first ref that matches wins.
    func openSession(for refs: [ControlProtocol.SessionRef]) -> OpenSession? {
        for ref in refs {
            let found: OpenSession?
            switch ref {
            case .key(let key): found = openSessions.first { $0.id.uuidString == key }
            case .resumeId(let id): found = openSessions.first { $0.resumeId == id }
            }
            if let found { return found }
        }
        return nil
    }

    /// Open a closed cloud row by running the teleport flow. Spawns a
    /// short-lived `RemoteSessionsBridge`, asks it to fetch the cloud
    /// session, saves the JSONL locally, and adds an OpenSession that
    /// resumes from the new local id.
    ///
    /// Branch checkout: if the cloud session was on a non-trivial branch,
    /// we attempt a `git checkout` automatically (no prompt — the sidebar
    /// flow is supposed to feel as direct as clicking a local row). If
    /// checkout fails, we still resume the session and surface the error
    /// via `teleportError`. Phase A keeps this simpler than LauncherView's
    /// dialog-based flow; PR 4 polish can re-introduce a confirmation if
    /// users want it.
    func openCloud(_ session: RemoteSession,
                   permissionMode: PermissionMode? = nil,
                   target: PaneTarget = .focused) {
        let mode = permissionMode ?? CanopySettings.shared.defaultPermissionMode
        Task { await openCloudAsync(session, permissionMode: mode, target: target) }
    }

    /// Most recent teleport error message, if any. Sidebar surfaces it via
    /// a toast. Cleared on successful teleport or when the user dismisses.
    var teleportError: String?

    /// Stages a teleport runs through. Used to drive the sidebar row
    /// spinner and the detail-pane overlay so the user can tell which
    /// part of the multi-second flow is currently running.
    enum TeleportStage: Equatable {
        case startingShim
        case downloading
        case checkingOutBranch(branch: String)

        var label: String {
            switch self {
            case .startingShim: return "Connecting…"
            case .downloading: return "Downloading session…"
            case .checkingOutBranch(let b): return "Switching to \(b)…"
            }
        }
    }

    /// Snapshot of an in-flight teleport. Sidebar matches `cloudId` to
    /// pick the row that should show the spinner; the detail pane reads
    /// `stage`/`title`/`project` to render its overlay.
    struct TeleportProgress: Equatable {
        let cloudId: String
        var stage: TeleportStage
        let title: String
        let project: String
    }

    /// In-flight teleport, or nil. Also acts as the "a teleport is
    /// already running" guard — concurrent flows would race on
    /// `teleportError`'s single slot.
    private(set) var teleporting: TeleportProgress?

    /// Back-compat accessor for callers that only need the id.
    var teleportingCloudId: String? { teleporting?.cloudId }

    func dismissTeleportError() { teleportError = nil }

    private func openCloudAsync(_ session: RemoteSession,
                                permissionMode: PermissionMode,
                                target: PaneTarget = .focused) async {
        guard teleporting == nil else {
            logger.info("openCloudAsync: a teleport is already in progress, ignoring")
            return
        }
        let projectLabel = (session.repoOwner.map { "\($0)/\(session.repoName ?? "?")" })
            ?? session.repoName
            ?? ""
        teleporting = TeleportProgress(
            cloudId: session.id,
            stage: .startingShim,
            title: session.summary,
            project: projectLabel
        )
        defer { teleporting = nil }
        teleportError = nil
        // 1. Resolve target cwd: prefer a unique matching recent clone; if
        //    zero matches or ambiguous, prompt the user with NSOpenPanel.
        guard let cwd = resolveTargetCwd(for: session) else {
            // User cancelled the folder picker.
            return
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDir),
              isDir.boolValue else {
            teleportError = "Working directory not found: \(cwd.path)"
            return
        }

        // Remember the picked directory so future teleports of sibling
        // sessions in the same repo auto-resolve without a second prompt.
        RecentDirectories.add(cwd)

        let bridge = RemoteSessionsBridge(cwd: cwd)
        do {
            try await bridge.start()
        } catch {
            teleportError = "Teleport failed: \(error.localizedDescription)"
            bridge.shutdown()
            return
        }
        defer { bridge.shutdown() }

        teleporting?.stage = .downloading
        let result: TeleportResult
        do {
            result = try await bridge.teleportSession(id: session.id)
        } catch {
            teleportError = "Teleport failed: \(error.localizedDescription)"
            return
        }

        // Auto-checkout the cloud session's branch when it's a real branch
        // name (skip "HEAD" / nil — those are detached / no-branch).
        if let branch = result.branch,
           !branch.isEmpty, branch != "HEAD" {
            teleporting?.stage = .checkingOutBranch(branch: branch)
            do {
                let ok = try await bridge.checkoutBranch(branch)
                if !ok {
                    try? await bridge.updateSkippedBranch(sessionId: session.id, branch: branch, failed: true)
                    teleportError = "Resumed locally but couldn't switch to branch '\(branch)'."
                }
            } catch {
                try? await bridge.updateSkippedBranch(sessionId: session.id, branch: branch, failed: true)
                teleportError = "Resumed locally but checkout failed: \(error.localizedDescription)"
            }
        }

        guard let localId = result.localSessionId else {
            teleportError = "Teleport completed but no local session id was returned."
            return
        }

        // Clear the teleport overlay before we mount SessionContainer.
        // SessionContainer shows its own SpawningOverlay (status == .spawning)
        // and we don't want two progress screens stacked on top of each other.
        teleporting = nil

        // Promote the cloud row to an OpenSession. The origin remembers the
        // cloud id so the sidebar can dedupe the cloud row out of view.
        let title = result.summary ?? session.summary
        let project = (session.repoOwner.map { "\($0)/\(session.repoName ?? "?")" })
            ?? cwd.lastPathComponent
        let accountChoice = self.accountChoice(resuming: localId)
        let opened = OpenSession(
            origin: .teleportedFrom(cloudSessionId: session.id, localPath: cwd),
            resumeId: localId,
            title: title,
            project: project,
            status: .spawning,
            permissionMode: permissionMode,
            claudeAccount: accountChoice.account,
            // The teleport bridge just wrote that transcript, so the flag is
            // factually true. Inert — a teleported session is local, and the
            // flag is only read on the SSH remote path — but left false it was
            // also UNCORRECTABLE: `backfillResumeId` returns early when the id
            // already matches, which for this site it always does.
            resumeIdIsExistingTranscript: true
        )
        opened.accountAutoSwitch = accountChoice.autoSwitch
        // Append (don't insert at top): match openNew's browser-tab
        // convention so cloud reopens don't push existing Open rows
        // around.
        openSessions.append(opened)
        // Drop the cloud row immediately so the sidebar reflects the new
        // state without waiting for the next /v1/sessions poll.
        cloud.removeAll { $0.id == session.id }
        switch target {
        case .focused: openInFocusedPane(opened.id)
        case .newPane:
            if !openInNewPane(opened.id) {
                // If cap reached, hint on focused pane BEFORE the fallback overwrites content.
                if panes.count >= Self.paneAbsoluteCap {
                    showCapReachedHintOnFocusedPane()
                }
                openInFocusedPane(opened.id)
            }
        }
        // Refresh recents + teleportedFromMap so the new local JSONL is
        // picked up correctly (the JSONL was just written by the extension).
        await refreshRecents()
    }

    /// Map a cloud session to a local working directory: auto-resolve only
    /// when exactly one recent clone matches by name. Multiple matches are
    /// ambiguous (different clones of the same repo), and we'd otherwise
    /// run `checkoutBranch` on the wrong working copy. Zero or multiple
    /// matches drop into an NSOpenPanel so the user can point at the
    /// correct local clone. Returns nil only when the user cancels.
    private func resolveTargetCwd(for session: RemoteSession) -> URL? {
        if let name = session.repoName?.lowercased() {
            let matches = RecentDirectories.load().filter { $0.lastPathComponent.lowercased() == name }
            if matches.count == 1, let only = matches.first {
                return only
            }
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let owner = session.repoOwner, let name = session.repoName {
            panel.message = "Pick the local clone of \(owner)/\(name) to teleport into"
        } else {
            panel.message = "Choose a local working directory for this remote session"
        }
        panel.prompt = "Use This Folder"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Close an open session: stop the shim, drop the strong refs, move the
    /// selection to the next-most-recently-active open session (or launcher
    /// when none are left).
    /// Hide a closed row from the sidebar. Local jsonls aren't deleted —
    /// the data stays on disk; we just don't surface the row anymore. The
    /// user can clear hidden ids later via the (TBD) Settings panel.
    func hideClosedSession(rowId: String) {
        // rowId formats: "local:<uuid>", "cloud:<session_*>"
        let parts = rowId.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return }
        let raw = String(parts[1])
        hiddenIds.insert(raw)
        SessionStorePersistence.saveHiddenIds(hiddenIds)
        logger.info("hideClosedSession id=\(raw, privacy: .public)")
    }

    func unhideAll() {
        hiddenIds.removeAll()
        SessionStorePersistence.saveHiddenIds(hiddenIds)
    }

    /// A session that died on its own, kept only long enough for the launcher to
    /// say so.
    ///
    /// It exists because the shim's `{type:"error"}` channel was write-only: the
    /// message was logged and the pane closed, so a user saw a flash and a
    /// launcher and nothing else (issue #194 — that is the hour issue #193 cost).
    ///
    /// `count` collapses a burst rather than showing the newest and hiding the
    /// rest, because the failure that motivated this killed EVERY pane at once —
    /// one cause, N panes. Bursts are collapsed by identical `message`, so two
    /// genuinely different failures stay two banners' worth of information rather
    /// than being averaged into one wrong number.
    struct SessionFailure: Equatable {
        var title: String
        var message: String
        var count: Int = 1
    }

    /// The most recent `SessionFailure`, or nil once dismissed. Read by every
    /// `DetailLauncher` on screen.
    ///
    /// Cleared when a launcher comes on screen by a user act while NONE was
    /// showing (`launcherIsOnScreen`): Cmd+click on New Session
    /// (`openLauncherInNewPane`), Cmd+N over a session pane
    /// (`openLauncherInFocusedPane`), a by-hand close that lands on the
    /// launcher (`closeSession`), and the launcher's Start (`Detail`). A
    /// launcher already on screen keeps its banner — Cmd+N over it, closing
    /// an unrelated pane beside it, or opening a second launcher next to it
    /// is not a fresh launcher, and the banner is one value every launcher
    /// pane reads. Without
    /// the clear, a failure with nowhere to show (the pane died while other
    /// panes were open) waited for the next launcher and surfaced on one
    /// opened hours later — measured 2026-09-16: died 20:37, shown 22:58, on
    /// two New Session panes at once. The crash closure's own `closeSession`
    /// keeps it (`keepingFailure: true`): a burst is N of those in a row, and
    /// the count is what they collapse into.
    var lastSessionFailure: SessionFailure?

    /// Whether some `DetailLauncher` is rendering right now: the pane-less
    /// one (`panes.isEmpty`) or any launcher pane.
    var launcherIsOnScreen: Bool {
        panes.isEmpty || panes.contains { $0.content == .launcher }
    }

    /// Records a session that died, for the launcher banner.
    ///
    /// `message` is nil when the shim never sent one — a bare non-zero exit, or a
    /// webview process that vanished — and the exit status is all there is. Saying
    /// "exited N" is worse than nothing only if it displaces something better, and
    /// here there is nothing better.
    func noteSessionFailure(title: String, message: String?, status: Int32) {
        let text = message ?? "The session process exited (status \(status))."
        let label = title.isEmpty ? "Untitled" : title
        if var existing = lastSessionFailure, existing.message == text {
            existing.count += 1
            lastSessionFailure = existing
        } else {
            lastSessionFailure = SessionFailure(title: label, message: text)
        }
        logger.error("session failure recorded: \(text, privacy: .public)")
    }

    /// The connection overlay's "Back to Launcher": the session's pane becomes a
    /// launcher in place, then the session closes. The pane is converted first
    /// so `closeSession` finds no pane to remove — without that, a multi-pane
    /// strip would lose the pane outright instead of showing a launcher in it.
    func replaceSessionWithLauncher(_ id: OpenSession.ID) {
        if !launcherIsOnScreen { lastSessionFailure = nil }
        for i in panes.indices {
            if case .session(let sid) = panes[i].content, sid == id {
                panes[i].content = .launcher
            }
        }
        closeSession(id, keepingFailure: true)
    }

    /// The connection overlay's "Close". A daemon or mirror row stays in Open, as with the pane's X.
    func closeLostSession(_ id: OpenSession.ID) {
        guard let session = openSessions.first(where: { $0.id == id }) else { return }
        guard session.isDaemonHosted || session.origin.mirrorTarget != nil else {
            closeSession(id, keepingFailure: false)
            makeFocusedPaneKeyResponder()
            return
        }
        // Retry's rule, kept past the bridge: after an announced restart the other Mac holds no sessions.
        if session.mirrorBridge?.expectsRestart == true { session.pendingMirrorOpen = .resume }
        guard let index = paneIndex(forSession: id) else { return }
        if panes.count == 1 { lastSessionFailure = nil }  // a launcher comes on screen; see `lastSessionFailure`
        closePane(at: index)
    }

    /// `keepingFailure`: see `lastSessionFailure`. No default, so a caller that forgets it is a
    /// compile error rather than a banner that never shows.
    ///
    /// A daemon session is only detached (its pane goes, the daemon keeps it,
    /// the row stays in Open) unless `removeRow` says the row itself is gone.
    func closeSession(_ id: UUID, keepingFailure: Bool, removeRow: Bool = false, mirrorEndReason: String? = nil) {
        guard let idx = openSessions.firstIndex(where: { $0.id == id }) else { return }
        let session = openSessions[idx]
        logger.info("closeSession id=\(id.uuidString, privacy: .public) project=\(session.project, privacy: .public)")
        if session.isDaemonHosted, !removeRow {
            detachDaemonSession(session)
            removePanesForClosedSession(id)
            if !panes.isEmpty {
                switch panes[focusedPaneIndex].content {
                case .session(let sid): selection = .session(sid)
                case .launcher: selection = .launcher
                }
            } else if case .session(let sel) = selection, sel == id {
                // The row is still open, so the browser-tab fallback below would reopen it.
                if !keepingFailure { lastSessionFailure = nil }
                selection = .launcher
            }
            return
        }
        session.shim?.stop(mirrorEndReason: mirrorEndReason)
        session.shim = nil
        session.webView = nil
        session.mirrorBridge?.close()
        session.mirrorBridge = nil
        session.terminal.close()
        openSessions.remove(at: idx)
        removePanesForClosedSession(id)

        // Derive selection from panes when possible; only fall back to the
        // browser-tab convention on openSessions when panes went empty.
        if !panes.isEmpty {
            switch panes[focusedPaneIndex].content {
            case .session(let sid): selection = .session(sid)
            case .launcher: selection = .launcher
            }
        } else if case .session(let sel) = selection, sel == id {
            if openSessions.isEmpty {
                // The launcher comes on screen here — see `lastSessionFailure`.
                if !keepingFailure { lastSessionFailure = nil }
                selection = .launcher
            } else {
                // The closed session held the only pane. Put the next open
                // session INTO a pane, not just into `selection` — Detail
                // renders the Launcher whenever `panes` is empty, so a
                // selection-only update would show the Launcher while the
                // sidebar highlights a live session.
                let target = idx < openSessions.count ? idx : openSessions.count - 1
                if openSessions[target].isDaemonHosted {
                    // Not pulled into the pane on its own: that would attach a session nobody asked for.
                    if !keepingFailure { lastSessionFailure = nil }
                    selection = .launcher
                } else {
                    openInFocusedPane(openSessions[target].id)
                }
            }
        }

        // The shim was just writing to the session's JSONL, so the on-disk
        // metadata is newer than `recents` (which only refreshes explicitly —
        // sidebar appear and post-teleport). Reload so the now-closed
        // session shows up in the Recents block immediately.
        Task { await refreshRecents() }
    }

    /// Open a directory in Finder, reporting whether Finder took it.
    ///
    /// The caller passes the session's SPAWN directory — "where this session
    /// started", which is also what `ShimProcess.openTerminal` opens. A
    /// session that has since relocated into a worktree therefore lands on its
    /// original folder; the two routes into a session's directory agreeing
    /// matters more than either one tracking the relocation, and changing both
    /// is its own piece of work (see the relocation learnings in CLAUDE.md).
    ///
    /// A remote session has no directory this machine can open, and callers
    /// are expected not to offer the action at all there rather than to let it
    /// fail here. A directory deleted out from under a still-open session is a
    /// different matter: `NSWorkspace.open` returns false and this logs it,
    /// and that log line is the WHOLE of the handling — both menu items
    /// discard the result, so to the user the row does nothing at all. Saying
    /// so is deliberate; a visible error here would be new behaviour, decided
    /// separately from the feature that added the row.
    ///
    /// Named `open`, not `reveal`, because that is what it does: revealing is
    /// `NSWorkspace.activateFileViewerSelecting(_:)`, which would select the
    /// folder in its PARENT window instead of opening it.
    @discardableResult
    func openInFinder(_ directory: URL) -> Bool {
        let opened = NSWorkspace.shared.open(directory)
        if !opened {
            logger.warning("openInFinder failed: \(directory.path, privacy: .public)")
        }
        return opened
    }

    /// Without `clearContents()` the write still succeeds, but into the item
    /// already there — leaving a previous copy's other representations (RTF, a
    /// file URL) for whichever a paste target prefers.
    func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// `workbench.action.reloadWindow`, from the extension host. A pane remounts
    /// on its own. A headless session (this process is the daemon) is started
    /// again here, and its clients that re-attach are told the session is
    /// restarting rather than dropped. The new host re-reads `WindowLook`; the page is
    /// written from that host's html, not from the one that asked.
    func reloadForExtensionHost(_ session: OpenSession) {
        let id = session.id
        let resumeId = session.resumeId
        let paned = panes.contains { pane in
            if case .session(let sid) = pane.content { return sid == id }
            return false
        }
        if paned {
            restartSession(id, notifyDaemon: false)
            return
        }
        restartSession(id, notifyDaemon: false, mirrorsReattach: true)
        if startHeadlessSession(resumeId: resumeId) == nil {
            logger.error("[look] session did not come back after reloadWindow (\(resumeId, privacy: .public))")
        }
    }

    /// Tear down a session's shim and webview and build both again, resuming
    /// the same conversation, without touching the row or the pane it sits in.
    ///
    /// The row stays where it is and the pane keeps its width, which is the
    /// whole difference from close-then-reopen: that path removes the session,
    /// re-derives selection, and appends a new row at the bottom of the Open
    /// block. It is also the only way to pick up a NEW CC extension build, or
    /// to recover a session whose CLI is wedged, short of losing its place.
    ///
    /// Resume is inherited rather than arranged here. `resumeId` already names
    /// the CLI's own transcript once a turn has landed (`backfillResumeId`
    /// writes it, and sets `resumeIdIsExistingTranscript` beside it), so the
    /// fresh shim resumes for the same reason reopening a closed row does. A
    /// session that has never taken a turn still holds `openNew`'s placeholder
    /// and correctly starts fresh — there is nothing yet to resume.
    ///
    /// **What "resuming" does not promise.** The fresh shim is handed this
    /// session's SPAWN `workingDirectory`, so a session that has since
    /// relocated into a worktree hits the same hole close-then-reopen already
    /// has: its transcript now lives under the WORKTREE's encoded project
    /// folder, the extension's local-disk precheck misses it, and the CLI
    /// starts a fresh conversation — announced only as a `system/status` frame
    /// carrying `resumeDropped: true`, which Canopy neither reads nor shows.
    /// Pre-existing, and not widened here except in that this makes it one
    /// click. See the relocation learnings in CLAUDE.md.
    ///
    /// An UNPANED open session lands in `.dormant`, not `.spawning`: nothing
    /// mounts a `SessionContainer` for it, so no shim would be built, and
    /// `.spawning` renders as the breathing "working" dot on a session that is
    /// running nothing. `startIfDormant(_:)` picks it up when a pane takes it.
    ///
    /// `mirrorsReattach`: the caller starts the session again before returning, so its
    /// mirror clients are told to re-attach rather than dropped (`ShimProcess.stop`).
    func restartSession(_ id: UUID, notifyDaemon: Bool = true, mirrorsReattach: Bool = false) {
        guard let session = openSessions.first(where: { $0.id == id }) else { return }
        // The daemon restarts its shim first; re-attaching before it answers
        // would find the old shim stopping and be refused.
        if notifyDaemon, session.isDaemonHosted, let control = daemonControl, session.daemonKey != nil {
            let bridge = session.mirrorBridge
            Task { [weak self] in
                switch await control.request("restart_session", Self.daemonRefParams(session)) {
                case .success:
                    // The daemon's `session_restarting` may have re-attached the pane already.
                    guard session.mirrorBridge === bridge else { return }
                    self?.restartSession(id, notifyDaemon: false)
                case .failure(let failure):
                    logger.error("restart_session failed: \(String(describing: failure), privacy: .public)")
                    self?.noteSessionFailure(title: session.title, message: "Could not restart the session (\(failure)).", status: -2)
                }
            }
            return
        }
        let isPaned = panes.contains { pane in
            if case .session(let sid) = pane.content { return sid == id }
            return false
        }
        logger.notice("""
            restartSession id=\(id.uuidString, privacy: .public) \
            resume=\(session.resumeId, privacy: .public) paned=\(isPaned)
            """)

        // The dying shim keeps its `boundSession`, deliberately — but the
        // reason is smaller than two earlier revisions of this comment
        // claimed, and the difference is recorded because both of them read
        // like verification. Clearing it arms `dismantleNSView`'s
        // `if shimProcess?.boundSession == nil { stop() }` backstop, and
        // `stop()`'s only idempotence is `guard proc.isRunning`, which is
        // still true milliseconds later when SwiftUI processes the re-mount.
        // So the second call re-runs the whole body. The claim was that this
        // crashes — `closeFile()` on an already-closed stdin handle raising an
        // `NSFileHandleOperationException` Swift cannot catch. **Measured on
        // this machine, it does not**: a doubled `closeFile()` is a no-op, in
        // isolation and in `stop()`'s exact shape (a live child ignoring
        // SIGTERM, the whole body run twice). Foundation invalidates the
        // descriptor and returns.
        //
        // What the second pass actually costs is a `pgrep` tree walk and a
        // `PeerNameStore.captureNow()` disk read, per restart, for nothing.
        // That is reason enough not to arm it — this function stops the shim
        // itself, synchronously, so a backstop has nothing to cover — but it
        // is not a crash, and nothing here should be read as guarding one.
        //
        // Note what follows for the quit-time sweep, since a previous revision
        // called it a hole: `stopOrphanedSessions` tests ownership only
        // (`session == nil || session?.shim !== shim`), and the retired shim
        // matches the second clause. It will call `stop()` on it again at
        // quit. That is the sweep working — the shim genuinely is owned by no
        // `OpenSession` — and it is why the sweep is left alone.
        //
        // The link's real cost while it dangles: `handleProcessExit` arrives
        // async and calls `resetActivityState()` ahead of its own
        // `isIntentionalStop` guard, so it can write into the live session and
        // the `StatusBarData` the new shim was handed — the same cleared flags
        // this function has already written, plus an emptied subagent list.
        // Bounded by the child's lifetime, and possibly never: the old shim is
        // held only by the outgoing coordinator, `terminationHandler` captures
        // it weakly, and `dismantleNSView` drops it — so it may deallocate
        // before the child dies and never run that path at all.
        session.shim?.stop(mirrorsReattach: mirrorsReattach)
        session.shim = nil
        session.mirrorBridge?.close()
        session.mirrorBridge = nil
        session.webView = nil

        session.statusBar.resetAll()
        session.statusBar.remoteHost = session.origin.remoteHost
        if case .mirror(let machineId, _, _) = session.origin {
            session.statusBar.mirrorMachine = remoteRosters[machineId]?.displayName ?? machineId
        }
        session.connection.status = .connected
        session.isThinking = false
        session.isAsking = false
        session.isWaiting = false
        session.todo = nil
        session.lastFatalError = nil
        session.status = isPaned ? .spawning : .dormant
        session.restartGeneration += 1
    }

    /// The login a local session starts on — the preferred one, or another
    /// when it is out of quota (`ClaudeAccountPicker`). Read off the
    /// numbers `ClaudeUsageDirect` fetched at launch and the running sessions
    /// keep current, plus any session already told "rejected" by its CLI.
    func launchAccountChoice(customApi: ModelProvider? = nil, now: Date = Date()) -> ClaudeAccountPicker.Choice {
        // A custom endpoint's quota is not the login's, so its limit says nothing here.
        if ShimProcess.sessionUsesCustomEndpoint(customApi) {
            return .init(account: ClaudeAccountStore.defaultAccount(), autoSwitch: nil)
        }
        let registry = SharedRateLimitData.shared
        let localEmail = ClaudeAccountInfo.current()?.email
        let choice = ClaudeAccountPicker.pick(
            preferred: ClaudeAccountStore.defaultAccount(),
            accounts: ClaudeAccountStore.load()
        ) { account in
            let hit = openSessions.lazy
                .filter { $0.origin.remoteHost == nil && $0.claudeAccount?.id == account?.id }
                .compactMap(\.statusBar.limitHit)
                .first { ($0.resetsAt ?? .distantPast) > now }
            if let hit { return .exhausted(limitLabel: hit.limitLabel, resetsAt: hit.resetsAt) }
            let key: RateLimitAccount.Key?
            if let account {
                let email = ClaudeAccountInfo.cachedInConfigDir(account.configURL)?.email
                key = ShimProcess.rateLimitKey(remoteEmail: email, localEmail: localEmail,
                                               host: account.configURL.path)
            } else {
                key = nil
            }
            return registry.existing(for: key)?.availability(now: now) ?? .unknown
        }
        if let note = choice.autoSwitch {
            logger.notice("launch account: \(note.fromName, privacy: .public) is at its \(note.limitLabel, privacy: .public) limit; starting on \(ClaudeAccountPicker.displayName(choice.account), privacy: .public)")
        }
        return choice
    }

    /// The login a local session starts on: a past session's own (`ClaudeAccountPicker.resumed`),
    /// or for a new one (nil) `launchAccountChoice`.
    func accountChoice(resuming sessionId: String?, customApi: ModelProvider? = nil) -> ClaudeAccountPicker.Choice {
        guard let sessionId, !ShimProcess.sessionUsesCustomEndpoint(customApi) else {
            return launchAccountChoice(customApi: customApi)
        }
        func login(_ account: ClaudeAccount?) -> ClaudeLogin? {
            guard let account else { return ClaudeAccountInfo.current()?.login }
            return ClaudeAccountInfo.cachedInConfigDir(account.configURL)?.login
        }
        let chosen = SwitchedAccountSessions.accountIds(for: sessionId)
        let owner = ClaudeSessionHistory.scanForTranscript(sessionId: sessionId).flatMap(ClaudeSessionHistory.ownerLogin(atPath:))
        let account = ClaudeAccountPicker.resumed(chosen: chosen, owner: owner, preferred: ClaudeAccountStore.defaultAccount(),
                                                  accounts: ClaudeAccountStore.load(), login: login)
        let began = owner.map { $0 == login(account) ? "this login" : "another login" } ?? "no recorded login"
        logger.notice("resume account: \(sessionId, privacy: .public) on \(ClaudeAccountPicker.displayName(account), privacy: .public); began on \(began, privacy: .public), \(chosen.count) choice(s) stored")
        return .init(account: account, autoSwitch: nil)
    }

    /// Moves a session to another login and restarts it on the same conversation.
    /// `mirrorsReattach` as for `restartSession`.
    func switchAccount(_ id: UUID, to account: ClaudeAccount?, mirrorsReattach: Bool = false) {
        guard let session = openSessions.first(where: { $0.id == id }) else { return }
        guard session.claudeAccount?.id != account?.id else { return }
        logger.notice("switchAccount id=\(id.uuidString, privacy: .public) account=\(account?.name ?? "default", privacy: .public)")
        if session.isDaemonHosted, let control = daemonControl, session.daemonKey != nil {
            // The daemon restarts the session on the new login; the row shows it only once that happened.
            var params = Self.daemonRefParams(session)
            params["accountId"] = account?.id ?? ""
            let bridge = session.mirrorBridge
            Task { [weak self] in
                switch await control.request("switch_account", params) {
                case .success:
                    session.claudeAccount = account
                    session.accountAutoSwitch = nil
                    // The daemon's `session_restarting` may have re-attached the pane already.
                    guard session.mirrorBridge === bridge else { return }
                    self?.restartSession(id, notifyDaemon: false)
                case .failure(let failure):
                    logger.error("switch_account failed: \(String(describing: failure), privacy: .public)")
                    self?.noteSessionFailure(title: session.title, message: "Could not switch the account (\(failure)).", status: -2)
                }
            }
            return
        }
        session.claudeAccount = account
        session.accountAutoSwitch = nil
        SwitchedAccountSessions.approve(session.resumeId, on: account)
        restartSession(id, mirrorsReattach: mirrorsReattach)
    }

    // MARK: - Refresh

    /// The loop that runs `loadRecents` passes; nil when none is running.
    @ObservationIgnored private var recentsRefresh: Task<Void, Never>?
    /// Passes are numbered from 1; a caller waits for one numbered pass.
    @ObservationIgnored private var recentsPassesStarted = 0
    @ObservationIgnored private var recentsPassesFinished = 0
    /// The loop runs until this pass has finished.
    @ObservationIgnored private var recentsPassWanted = 0
    @ObservationIgnored private var recentsPassWaiters: [(pass: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// True when any caller of the next pass asked to warm the search index.
    @ObservationIgnored private var recentsWarmRequested = false
    #if DEBUG
    /// Runs instead of `loadRecents` so the probe can count and hold passes.
    @ObservationIgnored var _probeRecentsLoad: ((_ warmSearchIndex: Bool) async -> Void)?
    #endif

    /// Reload the local JSONL list and the teleported-from map, one pass at a time.
    ///
    /// Overlapping passes in the logic probe filled the cooperative pool, and
    /// `GitWorktree.runCommand`'s helpers got no thread until `topLevel` timed
    /// out (`sample(1)`, 2026-12-08). A call during a pass queues the next
    /// pass, shared by every call during the running one, and returns when
    /// that pass ends. `newerPass: false` returns when the running pass ends.
    func refreshRecents(warmSearchIndex: Bool = true, newerPass: Bool = true) async {
        let running = recentsPassesStarted > recentsPassesFinished
        let pass = running && !newerPass ? recentsPassesStarted : recentsPassesStarted + 1
        if pass > recentsPassesStarted { recentsWarmRequested = recentsWarmRequested || warmSearchIndex }
        recentsPassWanted = max(recentsPassWanted, pass)
        if recentsRefresh == nil {
            recentsRefresh = Task { @MainActor in
                while recentsPassesFinished < recentsPassWanted {
                    recentsPassesStarted += 1
                    let warm = recentsWarmRequested
                    recentsWarmRequested = false
                    await loadRecents(warmSearchIndex: warm)
                    recentsPassesFinished += 1
                    let done = recentsPassesFinished
                    let ready = recentsPassWaiters.filter { $0.pass <= done }
                    recentsPassWaiters.removeAll { $0.pass <= done }
                    for waiter in ready { waiter.continuation.resume() }
                }
                recentsRefresh = nil
            }
        }
        guard recentsPassesFinished < pass else { return }
        await withCheckedContinuation { recentsPassWaiters.append((pass, $0)) }
    }

    /// One pass of `refreshRecents`. The teleported-from map is loaded
    /// separately so the recents list isn't blocked behind it on slow disks.
    private func loadRecents(warmSearchIndex: Bool) async {
        #if DEBUG
        if let fake = _probeRecentsLoad { return await fake(warmSearchIndex) }
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else { return }
        #endif
        // 1. Sessions list — render the sidebar as soon as this returns.
        let all = await Task.detached { ClaudeSessionHistory.loadAllSessions() }.value
        await MainActor.run { self.recents = all }
        // Warm the search index at launch so the first search does not wait
        // on a full header scan, and keep it current after that.
        if warmSearchIndex { refreshSearchIndex() }

        // 2. Teleport-from map — used only for cloud-row dedup. If it's
        //    slow, the user just sees the cloud row briefly until it
        //    finishes; nothing is blocked.
        let map = await Task.detached { ClaudeSessionHistory.loadTeleportedFromMap() }.value
        await MainActor.run { self.teleportedFromMap = map }
    }

    /// Hit the API for cloud sessions. Throws on auth/HTTP failure; callers
    /// should swallow and surface in the UI.
    func refreshCloud() async {
        do {
            let sessions = try await RemoteSessionsAPI.listAll()
            cloud = sessions
        } catch {
            logger.warning("refreshCloud failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Cloud polling

    /// Start refreshing cloud sessions on a 30-s cadence. Pauses when the
    /// sidebar is hidden (window minimized, app in background, etc.).
    func startCloudPolling() {
        guard cloudPollTask == nil else { return }
        cloudPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await self.isSidebarVisible {
                    await self.refreshCloud()
                }
                try? await Task.sleep(for: self.cloudPollInterval)
            }
        }
    }

    func stopCloudPolling() {
        cloudPollTask?.cancel()
        cloudPollTask = nil
    }

    // MARK: - Open-session reorder

    /// Pure core of drag-to-reorder. `visible` is the subset of `master` the
    /// sidebar is actually showing (filter-applied), in master order;
    /// `newVisible` is that list after the drag. The new visible order is
    /// written back into the visible slots of `master`, so hidden ids never
    /// change position.
    ///
    /// It takes the reordered list rather than `.onMove`'s offsets because a
    /// drag over the Open section no longer yields offsets that mean anything
    /// to `master` on their own — launcher rows are interleaved into those
    /// coordinates, so the caller strips them and hands the resulting session
    /// order straight in.
    ///
    /// Returns `master` unchanged when the visible order didn't actually move,
    /// or when `newVisible` isn't a permutation of `visible` (a caller bug —
    /// writing back a different SET would silently drop or duplicate rows).
    /// Checked as count plus set membership, which is exact only because
    /// `visible` never holds duplicates — the one production caller passes
    /// session ids, one per open session.
    static func applyVisibleOrder<T: Hashable>(
        master: [T],
        visible: [T],
        newVisible: [T]
    ) -> [T] {
        guard newVisible != visible,
              newVisible.count == visible.count,
              Set(newVisible) == Set(visible) else { return master }
        let visibleSet = Set(visible)
        var iterator = newVisible.makeIterator()
        return master.map { id in
            visibleSet.contains(id) ? (iterator.next() ?? id) : id
        }
    }

    /// Handle a drag-reorder from the sidebar's Open section. Offsets are in
    /// visible-row coordinates, and those rows are sessions AND launchers
    /// mixed — on top of which the filter may be hiding some session rows.
    ///
    /// One drag, two writes, because the two halves have different masters. A
    /// session row's order lives in `openSessions`, where filter-hidden rows
    /// keep their slots (`applyVisibleOrder`); a launcher row has no master
    /// but the pane strip itself. So the sessions are written back first and
    /// the pane order is then rebuilt, anchoring each launcher to the paned row
    /// it follows. Moving the launcher pane by index instead desynchronises the
    /// two the moment one drag moves a launcher and a session at once
    /// (multi-row drag), and — the case that forced this design — whenever a
    /// session is dragged PAST a launcher, since the launcher's index means
    /// nothing once its neighbours have permuted.
    ///
    /// **A launcher follows the drop when the row list can describe it, and
    /// keeps the strip's anchor when it cannot** — `draggedLauncherAnchors` is
    /// where that line falls. The row list is filter-applied, so a launcher
    /// sitting behind a hidden paned row has no truthful anchor in it, and
    /// re-reading every launcher from the rows re-homed those to the nearest
    /// VISIBLE row, sliding live panes across the strip on a drag that never
    /// touched them. Four independent reviewers found that, two by executing
    /// it; the degenerate case is a `.closedOnly` filter, where no paned row is
    /// visible at all and every launcher would collapse to the head.
    ///
    /// Selection is untouched — only positions change, matching browser-tab
    /// behaviour. Cmd+Ctrl+1..9 and Cmd+Shift+[/] both consume the visible
    /// open rows directly, so their targets follow the new order automatically.
    func moveOpenRows(fromOffsets: IndexSet, toOffset: Int) {
        let visible = visibleRows.filter(\.isOpen)
        // UI-supplied offsets: reject out-of-range input instead of letting
        // Array.move trap. (IndexSet can't hold negatives, so max() covers
        // the from side.)
        guard (fromOffsets.max() ?? -1) < visible.count,
              toOffset >= 0, toOffset <= visible.count else { return }
        var moved = visible
        moved.move(fromOffsets: fromOffsets, toOffset: toOffset)
        guard moved.map(\.id) != visible.map(\.id) else { return }

        let masterIds = openSessions.map(\.id)
        let newOrder = Self.applyVisibleOrder(
            master: masterIds,
            visible: visible.compactMap(Self.sessionId),
            newVisible: moved.compactMap(Self.sessionId)
        )
        if newOrder != masterIds {
            let byId = Dictionary(uniqueKeysWithValues: openSessions.map { ($0.id, $0) })
            openSessions = newOrder.compactMap { byId[$0] }
        }
        applyPaneOrder(Self.placingLaunchers(
            panes,
            rank: rowRank(),
            anchors: Self.draggedLauncherAnchors(
                movedRows: moved,
                pickedUp: fromOffsets.compactMap { idx -> PaneSlot.ID? in
                    guard visible.indices.contains(idx),
                          case .launcher(let slot) = visible[idx] else { return nil }
                    return slot
                },
                panes: panes
            )
        ))
        logger.info("moveOpenRows from=\(fromOffsets.map(String.init).joined(separator: ","), privacy: .public) to=\(toOffset)")
    }

    /// The session behind a row, or nil for a launcher / closed row.
    private static func sessionId(_ row: SidebarRow) -> OpenSession.ID? {
        if case .open(let s) = row { return s.id }
        return nil
    }

    /// The pane rendering `slot`, or nil if that pane is gone. The sidebar's
    /// launcher rows resolve their pane through this — three inline copies of
    /// `panes.firstIndex(where:)` lived in the view layer, which the probe
    /// cannot reach at all, and one of them decides which pane a close X tears
    /// down.
    func paneIndex(forSlot slot: PaneSlot.ID) -> Int? {
        panes.firstIndex { $0.id == slot }
    }

    /// True when the sidebar's rows hold nothing but launcher rows — every
    /// session row filtered away, or none open at all. The Open section is
    /// still drawn in that state, so the empty state has to ask this rather
    /// than `rows.isEmpty`, which a launcher pane makes unreachable.
    ///
    /// Takes the rows rather than reading `visibleRows`: the caller has them
    /// already, and a pure function is one the probe can reach — the view it
    /// serves is not.
    static func holdsOnlyLauncherRows(_ rows: [SidebarRow]) -> Bool {
        !rows.contains { row in
            if case .launcher = row { return false }
            return true
        }
    }

    /// Each open session's index in `openSessions` — the master order, which
    /// is filter-blind and so is NOT the sidebar's open block once a row is
    /// hidden or a launcher is interleaved.
    private func rowRank() -> [OpenSession.ID: Int] {
        var rank: [OpenSession.ID: Int] = [:]
        for (i, session) in openSessions.enumerated() { rank[session.id] = i }
        return rank
    }

    /// Re-order the panes so their left-to-right order matches the order their
    /// rows hold in the sidebar: session panes follow `openSessions`, and each
    /// launcher pane keeps the session pane it currently sits behind.
    ///
    /// Launcher panes used to hold their slot INDEX here, which was right only
    /// while they had no row. A launcher's ROW POSITION is derived from the
    /// strip (session rows run the other way — `openSessions` is their master),
    /// so for a launcher the two can never visibly disagree — what an index costs is the drop: rows
    /// [A][L][B], drag A to the bottom, and the drop reads [L][B][A], while
    /// pinning L at index 1 renders [B][L][A]. Self-consistent, and not what
    /// the user just dropped. Anchoring is what lets the strip follow it.
    ///
    /// The session half is a plain sort, not a move of just the dragged pane,
    /// and that is safe *because* `moveRowFollowingPaneAssignment` keeps the
    /// two orders in agreement everywhere else — a drag is the only thing that
    /// can put them out of step, so there is never stale disagreement for a
    /// sort to snap back. An earlier revision moved only the dragged panes and
    /// pinned filter-hidden ones by slot; three separate ordering bugs came out
    /// of that (a multi-row drag, and a drag crossing a hidden pane, both with
    /// and without an unpaned row in the mix). Sorting has none of those cases
    /// because it never reasons about indices. Do not "optimise" it back into
    /// a targeted move without first re-establishing that the orders can drift.
    ///
    /// Filter-hidden rows need no special handling: `applyVisibleOrder` keeps
    /// them at their master positions, so reading the order straight off
    /// `openSessions` already accounts for them. (`_probeSeedOpenSessions` is
    /// the one writer that can manufacture a disagreeing state — that is what
    /// it exists for, and it is `#if DEBUG`.)
    ///
    /// Anchors are read from the CURRENT pane order, because nothing about the
    /// launchers moved on the routes that reach this. The one route that knows
    /// better — `moveOpenRows` — bypasses this function entirely and calls
    /// `placingLaunchers` with anchors of its own.
    private func syncPaneOrderToRows() {
        applyPaneOrder(Self.placingLaunchers(
            panes,
            rank: rowRank(),
            anchors: Self.launcherAnchors(inPaneOrder: panes)
        ))
    }

    /// Commit a rebuilt pane strip. Focus follows slot IDENTITY rather than
    /// slot position, which is also why it survives the focused pane being a
    /// launcher. A no-op when the order is unchanged, so callers can run it
    /// unconditionally.
    ///
    /// The guard compares slot IDS only, so a `newPanes` that differs from the
    /// current strip in `content` or `preferredWidth` alone is DISCARDED, not
    /// applied. That is a constraint on callers, not a cheap safety net: every
    /// one of them passes a permutation of the same `PaneSlot` values.
    private func applyPaneOrder(_ newPanes: [PaneSlot]) {
        guard newPanes.map(\.id) != panes.map(\.id) else { return }
        let focusedSlotId = panes.indices.contains(focusedPaneIndex)
            ? panes[focusedPaneIndex].id
            : nil
        panes = newPanes
        if let focusedSlotId,
           let newIndex = panes.firstIndex(where: { $0.id == focusedSlotId }) {
            focusedPaneIndex = newIndex
        }
    }

    // MARK: - Row/pane correspondence (pure)

    /// Where one launcher pane sits in the row order: immediately behind the
    /// row of `after`, or at the head of the open block when nil.
    struct LauncherAnchor: Equatable {
        let slot: PaneSlot.ID
        let after: OpenSession.ID?
    }

    /// Insert a row per launcher pane into the sidebar's already-sorted,
    /// already-filtered open rows, so the Open block reads as the pane strip:
    /// launchers in pane order, interleaved among the session rows. It is one
    /// row per pane only while the filter hides nothing — a hidden session's
    /// pane has no row, which is the filter working, not this function.
    ///
    /// A launcher's position is expressed as **the session pane it sits behind**
    /// — never as a count of preceding rows. The first version counted, and a
    /// count is only an anchor while every paned row is visible: with the
    /// filter hiding one, "behind the 2nd paned pane" and "after the 2nd
    /// visible paned row" name different places, and the drawn order inverted
    /// against the strip. Ids do not drift, so the same anchor vocabulary now
    /// runs in both directions and `launcherAnchors(inRowOrder:panes:)` is this
    /// function's inverse by construction rather than by coincidence.
    ///
    /// When a launcher's own anchor row is hidden, the launcher slides LEFT to
    /// the nearest visible paned row (head, if there is none) — left, never
    /// right, since sliding right would put it after a pane it sits before and
    /// invert the order against the strip. Left is not the unique placement
    /// (an unpaned row constrains nothing, so a spot just past one would read
    /// the same); it is the only one the anchor vocabulary can name.
    static func interleavingLaunchers(
        into rows: [SidebarRow],
        panes: [PaneSlot]
    ) -> [SidebarRow] {
        guard panes.contains(where: { if case .launcher = $0.content { return true } else { return false } })
        else { return rows }

        // `sorted(_:)` puts the open block first, and launcher rows belong in
        // it — never among the closed rows under their date/project headings.
        let openRows = Array(rows.prefix { $0.isOpen })
        let closedRows = Array(rows.dropFirst(openRows.count))
        let visibleSessions = Set(openRows.compactMap(sessionId))

        // Walk the strip once, remembering the last session pane whose row is
        // actually on screen. That is each launcher's effective anchor.
        var head: [PaneSlot.ID] = []
        var behind: [OpenSession.ID: [PaneSlot.ID]] = [:]
        var lastVisible: OpenSession.ID?
        for slot in panes {
            switch slot.content {
            case .session(let sid):
                if visibleSessions.contains(sid) { lastVisible = sid }
            case .launcher:
                if let anchor = lastVisible {
                    behind[anchor, default: []].append(slot.id)
                } else {
                    head.append(slot.id)
                }
            }
        }

        var out: [SidebarRow] = head.map(SidebarRow.launcher)
        out.reserveCapacity(rows.count + head.count + behind.values.reduce(0) { $0 + $1.count })
        var emitted = Set(head)
        for row in openRows {
            out.append(row)
            guard let sid = sessionId(row), let trailing = behind[sid] else { continue }
            out.append(contentsOf: trailing.map(SidebarRow.launcher))
            emitted.formUnion(trailing)
        }
        // A launcher whose anchor row somehow never appeared still ships, at the
        // end of the open block. Unreachable while every anchor is drawn from
        // `visibleSessions` above; kept because the alternative is a live pane
        // with no row, which is the bug this whole file exists to prevent.
        for slot in panes where !emitted.contains(slot.id) {
            if case .launcher = slot.content { out.append(.launcher(slot.id)) }
        }
        return out + closedRows
    }

    /// The anchors to rebuild the strip with after a drag: the pane strip's own
    /// anchors, overridden by the row order for every launcher the rows can
    /// speak for.
    ///
    /// The dividing line is **whether the row list can describe that launcher
    /// faithfully**, not whether the user grabbed it. A drag of a SESSION
    /// across a launcher moves the launcher too — rows `[A][L][B]`, drag A to
    /// the bottom, and the drop says `[L][B][A]`; keeping L behind A there
    /// renders `[B][A][L]` and breaks the contract that the panes follow the
    /// order you dropped. So a launcher follows the rows whenever its anchor is
    /// the head or a session whose row is visible.
    ///
    /// It does NOT when its anchor row is filtered out: the rows simply do not
    /// contain that position, so reading one back re-homes the launcher to the
    /// nearest visible row and slides a live pane across the strip on a drag
    /// that never touched it. A launcher the user did pick up is the exception
    /// to the exception — that drop is a statement about that launcher, and it
    /// outranks the strip.
    static func draggedLauncherAnchors(
        movedRows: [SidebarRow],
        pickedUp: [PaneSlot.ID],
        panes: [PaneSlot]
    ) -> [LauncherAnchor] {
        let base = launcherAnchors(inPaneOrder: panes)
        guard !base.isEmpty else { return base }
        // Deliberately NOT gated on `pickedUp` being non-empty: a drag that
        // grabs no launcher still moves the session rows a launcher is
        // anchored between, so every launcher is re-resolved on every drag.
        let dragged = Set(pickedUp)

        // With no paned session row on screen — a `.closedOnly` filter, or a
        // project filter excluding every paned session — the row list cannot
        // say where a launcher sits relative to the SESSION panes at all. Every
        // anchor would read as "leftmost" and the drag would drive the session
        // panes to the right end of the strip. All the rows can carry in that
        // state is the order of launchers that share one anchor, which the
        // re-ordering below does; two launchers behind DIFFERENT hidden panes
        // stay put, because swapping them means crossing a pane the rows never
        // showed.
        let paned = panedSessionIds(panes)
        let visibleSessions = Set(movedRows.compactMap(sessionId))
        let rowsCanAnchor = visibleSessions.contains(where: paned.contains)
        let fromRows = Dictionary(
            launcherAnchors(inRowOrder: movedRows, panes: panes).map { ($0.slot, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var resolved = base.map { anchor -> LauncherAnchor in
            // Head-anchored launchers are always expressible: "leftmost" is a
            // position the row list has.
            let describable = anchor.after.map(visibleSessions.contains) ?? true
            guard rowsCanAnchor, describable || dragged.contains(anchor.slot),
                  let fromRow = fromRows[anchor.slot] else { return anchor }
            return fromRow
        }

        // `placingLaunchers` keeps the array's order for launchers sharing an
        // anchor, so this is how two launchers behind one session swap when
        // their rows do. Stable sort. The `?? Int.max` is defensive only —
        // every launcher pane has a row and launcher rows are never filtered,
        // so `movedRows` ranks all of them.
        let rowRank = Dictionary(
            movedRows.compactMap { row -> PaneSlot.ID? in
                if case .launcher(let slot) = row { return slot }
                return nil
            }.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        resolved.sort { (rowRank[$0.slot] ?? Int.max) < (rowRank[$1.slot] ?? Int.max) }
        return resolved
    }

    /// Read each launcher's anchor off the pane strip: the session pane to its
    /// left, or nil when it is leftmost.
    static func launcherAnchors(inPaneOrder panes: [PaneSlot]) -> [LauncherAnchor] {
        var out: [LauncherAnchor] = []
        var previousSession: OpenSession.ID?
        for slot in panes {
            switch slot.content {
            case .session(let sid): previousSession = sid
            case .launcher: out.append(LauncherAnchor(slot: slot.id, after: previousSession))
            }
        }
        return out
    }

    /// Read each launcher's anchor off a row order: the nearest PANED open row
    /// above it, or nil when there is none. Inverse of
    /// `interleavingLaunchers(into:panes:)` — unpaned rows are skipped there
    /// and skipped here, which is what makes the pair round-trip.
    static func launcherAnchors(
        inRowOrder rows: [SidebarRow],
        panes: [PaneSlot]
    ) -> [LauncherAnchor] {
        let panedSessions = panedSessionIds(panes)
        var out: [LauncherAnchor] = []
        var previousSession: OpenSession.ID?
        for row in rows {
            switch row {
            case .open(let session):
                if panedSessions.contains(session.id) { previousSession = session.id }
            case .launcher(let slot):
                out.append(LauncherAnchor(slot: slot, after: previousSession))
            case .closedLocal, .closedCloud, .remoteLive:
                break
            }
        }
        return out
    }

    /// Rebuild the pane strip: session panes sorted by their rows' `rank`,
    /// each launcher pane re-inserted behind its anchor.
    ///
    /// Returns the input unchanged if the result would not be a permutation of
    /// it. Every branch here is meant to preserve the panes exactly, so that
    /// guard only fires on a bug — but the failure it prevents is a pane (and
    /// its live WKWebView) silently vanishing from the strip.
    static func placingLaunchers(
        _ panes: [PaneSlot],
        rank: [OpenSession.ID: Int],
        anchors: [LauncherAnchor]
    ) -> [PaneSlot] {
        // Ties are real — panes pointing at a session no longer in
        // `openSessions` violate an invariant `removePanesForClosedSession`
        // maintains, and they all share `Int.max` while parked at the end — and
        // they keep their current relative order because Swift's sort IS
        // stable and documented as such (SE-0372, implemented in Swift 5.8).
        // An earlier revision tie-broke on the pane's index explicitly, on a
        // comment asserting the opposite; the guarantee makes that dead weight.
        let sessionPanes = panes
            .filter { if case .session = $0.content { return true } else { return false } }
            .sorted { sessionRank($0, rank) < sessionRank($1, rank) }

        let launcherPanes = Dictionary(
            panes.compactMap { slot -> (PaneSlot.ID, PaneSlot)? in
                if case .launcher = slot.content { return (slot.id, slot) }
                return nil
            },
            uniquingKeysWith: { first, _ in first }
        )
        // No early return for the launcher-free case: it would skip the
        // permutation guard at the bottom, which the doc above claims covers
        // this function. With no launchers `head` and `behind` stay empty and
        // `out` is just `sessionPanes`, so the general path is already right.
        let panedSessions = panedSessionIds(panes)
        var head: [PaneSlot] = []
        var behind: [OpenSession.ID: [PaneSlot]] = [:]
        var placed: Set<PaneSlot.ID> = []
        for anchor in anchors {
            guard let slot = launcherPanes[anchor.slot], !placed.contains(anchor.slot) else { continue }
            placed.insert(anchor.slot)
            // An anchor naming a session with no pane can't be honoured; the
            // head is the safe fallback because it never drops the pane.
            if let after = anchor.after, panedSessions.contains(after) {
                behind[after, default: []].append(slot)
            } else {
                head.append(slot)
            }
        }

        var out = head
        for pane in sessionPanes {
            out.append(pane)
            if case .session(let sid) = pane.content, let trailing = behind[sid] {
                out.append(contentsOf: trailing)
            }
        }
        // A launcher no anchor mentioned (caller bug) still ships, at the end.
        out.append(contentsOf: panes.filter { !placed.contains($0.id) && launcherPanes[$0.id] != nil })

        guard Set(out.map(\.id)) == Set(panes.map(\.id)), out.count == panes.count else { return panes }
        return out
    }

    private static func sessionRank(_ slot: PaneSlot, _ rank: [OpenSession.ID: Int]) -> Int {
        guard case .session(let sid) = slot.content else { return Int.max }
        return rank[sid] ?? Int.max
    }

    private static func panedSessionIds(_ panes: [PaneSlot]) -> Set<OpenSession.ID> {
        Set(panes.compactMap { slot -> OpenSession.ID? in
            if case .session(let sid) = slot.content { return sid }
            return nil
        })
    }

    /// Move `sessionId`'s row so its rank among paned rows matches its pane's
    /// rank among session panes. The sidebar reads as a map of the pane strip,
    /// so when a session enters a pane by a route that doesn't already place it
    /// correctly — a plain click loading an unpaned session into the focused
    /// pane, or Cmd+Shift+[/] cycling — **the row is what moves, never the
    /// pane**. Reordering panes instead would yank the session out of the pane
    /// the user just put it in, which is the strictly worse surprise.
    ///
    /// The rank check is not an optimization, it is what keeps this quiet: it
    /// makes the call a no-op whenever the two ranks already agree. That covers
    /// a freshly-opened session, whose row `openNew` appended to the bottom
    /// just before its pane was appended — without the check the row would jump
    /// above any unpaned rows sitting below the last paned one on every such
    /// open. (`openInNewPane` is a different route and never reaches here; it
    /// calls `syncPaneOrderToRows` instead.)
    ///
    /// It is NOT a no-op for every new session, and the doc used to claim that
    /// wrongly: `openNew`'s default target is `.focused`, so opening into an
    /// existing pane (Cmd+O, the launcher's Start without Cmd, a plain click on
    /// a closed row) does move the fresh row up to that pane's rank whenever
    /// the focused pane isn't the last SESSION pane — this ranks among session
    /// panes, so a launcher sitting rightmost doesn't count. That is this
    /// function working.
    ///
    /// Sessions already in a pane are untouched — `openInFocusedPane`'s
    /// focus-only branch never calls this, so pure selection still moves
    /// nothing.
    ///
    /// Filter-blind, exactly like `syncPaneOrderToRows` — neither reads
    /// `visibleRows`. Mapping the visible order onto the master one is
    /// `moveOpenRows`' job (`applyVisibleOrder`), and both helpers edit the
    /// master order, which is what has to be right once the filter clears. So
    /// a hidden paned row still counts toward the ranks here and can be the
    /// anchor the insert lands next to.
    private func moveRowFollowingPaneAssignment(_ sessionId: OpenSession.ID) {
        guard let paneIdx = paneIndex(forSession: sessionId) else { return }
        let sessionSlots = panes.indices.filter {
            if case .session = panes[$0].content { return true }
            return false
        }
        guard let paneRank = sessionSlots.firstIndex(of: paneIdx) else { return }

        let panedIds: Set<OpenSession.ID> = Set(panes.compactMap { slot in
            if case .session(let id) = slot.content { return id }
            return nil
        })
        let rowRanking = openSessions.map(\.id).filter { panedIds.contains($0) }
        guard let rowRank = rowRanking.firstIndex(of: sessionId),
              rowRank != paneRank,
              let from = openSessions.firstIndex(where: { $0.id == sessionId })
        else { return }

        var reordered = openSessions
        let moved = reordered.remove(at: from)
        let othersInRowOrder = reordered.map(\.id).filter { panedIds.contains($0) }
        // Anchor on the paned row this pane sits to the RIGHT of, and land
        // directly after it (or directly before the first paned row when this
        // is the leftmost pane). Anchoring on the row that should FOLLOW us
        // also satisfies the ranking, but lands us on the far side of any
        // unpaned rows in between — a longer, more visible jump for the same
        // result. Either way the anchor is a paned row, never an absolute
        // index, so unpaned rows keep their positions.
        let insertAt: Int
        if paneRank == 0 {
            insertAt = othersInRowOrder.first
                .flatMap { first in reordered.firstIndex { $0.id == first } } ?? 0
        } else if paneRank - 1 < othersInRowOrder.count,
                  let predecessor = reordered.firstIndex(
                      where: { $0.id == othersInRowOrder[paneRank - 1] }) {
            insertAt = predecessor + 1
        } else {
            insertAt = reordered.count
        }
        reordered.insert(moved, at: insertAt)
        openSessions = reordered
    }

    // MARK: - Panes

    enum PaneTarget: Equatable { case focused, newPane }

    /// Wake a launch-restored session that a pane has just taken.
    ///
    /// `.dormant` means "open row, no shim" (see `OpenSession.Status`), and a
    /// pane assignment is exactly the moment that stops being true:
    /// `SessionContainer` mounts, `WebViewContainer` spawns the shim, and
    /// `SessionContainer`'s own 1.2 s task flips the status to `.live` (that
    /// task lives in `SessionContainer.body`, not in `WebViewContainer`).
    /// Moving to `.spawning` here rather than letting `SessionContainer`
    /// recognise `.dormant` keeps the case honest — a `.dormant` session is one with no shim, full stop —
    /// and gets the SpawningOverlay plus the breathing dot for free.
    ///
    /// Called from every route that puts a session into a pane, which is only
    /// ever `openInFocusedPane` (its seed and content-swap branches; the
    /// already-paned branch is a focus change and touches no content),
    /// `openInLauncherPane` and `openInNewPane`. `applyRestoreSnapshot` builds its paned sessions as
    /// `.spawning` directly instead of routing through here.
    private func startIfDormant(_ sessionId: OpenSession.ID) {
        guard let session = openSessions.first(where: { $0.id == sessionId }),
              session.status == .dormant else { return }
        session.status = .spawning
    }

    /// Show `sessionId` in the focused pane, honoring one-session-one-pane:
    /// - `panes` empty (fresh launch) → seed the first pane with this session
    ///   at paneDefaultWidth.
    /// - Session already lives in another pane → focus jumps to *that* pane
    ///   instead of duplicating. The caller's focused pane is left untouched.
    ///   This is the branch Cmd+Ctrl+1..9's "Show Session N" label leans on
    ///   for its focus-jump fallback; sidebar clicks route through here too.
    /// - Otherwise → replace the focused pane's content with the session.
    /// `makeFocusedPaneKeyResponder()` runs on the last two branches;
    /// the empty-panes seed branch relies on `WebViewContainer.makeNSView`'s
    /// own async first-responder handoff since the WKWebView doesn't exist
    /// yet at mutation time.
    func openInFocusedPane(_ sessionId: OpenSession.ID) {
        guard openSessions.contains(where: { $0.id == sessionId }) else { return }
        if panes.isEmpty {
            // Do NOT call schedulePaneResize here — WeightedPaneLayout
            // gives a single pane the whole detail column regardless of
            // its weight, so it fills whatever width the user already
            // has. Running the sizer would force-shrink a manually-
            // widened window down to paneDefaultWidth on plain-click
            // session open.
            panes = [PaneSlot(content: .session(sessionId), preferredWidth: Self.paneDefaultWidth)]
            focusedPaneIndex = 0
            startIfDormant(sessionId)
            syncSelectionToFocusedPane()
            return
        }
        // If this session already lives in a pane, focus that one instead of
        // duplicating (one session, one pane invariant).
        if let idx = paneIndex(forSession: sessionId) {
            focusedPaneIndex = idx
            syncSelectionToFocusedPane()
            makeFocusedPaneKeyResponder()
            return
        }
        assignSession(sessionId, toPane: focusedPaneIndex)
        syncSelectionToFocusedPane()
        makeFocusedPaneKeyResponder()
    }

    private func assignSession(_ sessionId: OpenSession.ID, toPane idx: Int) {
        panes[idx].content = .session(sessionId)
        startIfDormant(sessionId)
        moveRowFollowingPaneAssignment(sessionId)
    }

    /// Put a session into the launcher pane that started it, leaving focus
    /// wherever the user has since moved it. False when that pane no longer
    /// exists or no longer shows a launcher.
    private func openInLauncherPane(_ sessionId: OpenSession.ID, paneId: PaneSlot.ID) -> Bool {
        guard let idx = panes.firstIndex(where: { $0.id == paneId }),
              panes[idx].content == .launcher else { return false }
        if idx == focusedPaneIndex {
            openInFocusedPane(sessionId)
            return true
        }
        assignSession(sessionId, toPane: idx)
        return true
    }

    /// Snapshot of cycle-eligible sessions for the focused pane. Sessions
    /// currently in another pane are excluded (one-session-one-pane
    /// invariant would otherwise turn cycle into a focus-jump — the
    /// "cycle inside this pane" mental model breaks). Callers use this
    /// for both the cycle action and the menu-enable predicate so both
    /// stay in perfect lockstep.
    private struct FocusedPaneCycleContext {
        let available: [UUID]
        let currentSid: UUID?
    }

    private func focusedPaneCycleContext() -> FocusedPaneCycleContext? {
        guard !panes.isEmpty else { return nil }
        let visibleOpenIds = visibleRows.compactMap { row -> UUID? in
            if case .open(let s) = row { return s.id } else { return nil }
        }
        let occupiedElsewhere: Set<UUID> = Set(panes.enumerated().compactMap { pair in
            let (idx, slot) = pair
            guard idx != focusedPaneIndex,
                  case .session(let sid) = slot.content else { return nil }
            return sid
        })
        let currentSid: UUID? = {
            if case .session(let id) = focusedPane?.content { return id }
            return nil
        }()
        let available = visibleOpenIds.filter { id in
            !occupiedElsewhere.contains(id) || id == currentSid
        }
        return FocusedPaneCycleContext(available: available, currentSid: currentSid)
    }

    /// True when Cmd+Shift+[/] would visibly change the focused pane's
    /// content. Menu items bind to this so the shortcut greys out (rather
    /// than silently no-op'ing) when the focused pane already shows the
    /// only cycle-eligible session, or nothing eligible exists.
    var canCycleFocusedPaneSession: Bool {
        guard let ctx = focusedPaneCycleContext() else { return false }
        return ctx.available.contains { $0 != ctx.currentSid }
    }

    /// Cycle the focused pane's session to the prev/next entry in the
    /// sidebar's visible open rows. See `focusedPaneCycleContext` for
    /// how "eligible" is defined. No-op when nothing eligible would
    /// produce a visible change (menu items also `.disabled` in that state).
    func cycleFocusedPaneSession(delta: Int) {
        guard let ctx = focusedPaneCycleContext(), !ctx.available.isEmpty else { return }
        let start = ctx.currentSid.flatMap { ctx.available.firstIndex(of: $0) } ?? -1
        let n = ctx.available.count
        let next: Int
        if start < 0 {
            next = delta > 0 ? 0 : n - 1
        } else {
            next = ((start + delta) % n + n) % n
        }
        openInFocusedPane(ctx.available[next])
    }

    /// Cmd+J's targets: the visible open sessions that owe the user
    /// something, `Needs you` before `Done · unseen`, each in sidebar order.
    /// Independent of the grouping mode, so the shortcut means the same
    /// thing whether or not the sidebar shows the Status sections.
    var attentionSessionIds: [UUID] { attentionSessionIds(keeping: nil) }

    /// `keeping` is ranked as if still unread: see `lastUnreadClear`.
    func attentionSessionIds(keeping kept: UUID?) -> [UUID] {
        let unread = kept.map { unreadSessionIds.union([$0]) } ?? unreadSessionIds
        return SidebarStatusGroup.sections(visibleRows.filter(\.isOpen)) { unread.contains($0) }
            .filter { $0.group == .needsYou || $0.group == .unseen }
            .flatMap(\.rows)
            .compactMap { row in
                if case .open(let s) = row { return s.id } else { return nil }
            }
    }

    /// The target after (or before, for a negative `delta`) `current`,
    /// wrapping. When `current` is not a target, forward starts at the first
    /// and backward at the last. Nil only when there are no targets.
    static func nextAttentionTarget(_ targets: [UUID], current: UUID?, delta: Int) -> UUID? {
        guard !targets.isEmpty else { return nil }
        guard let current, let i = targets.firstIndex(of: current) else {
            return delta > 0 ? targets.first : targets.last
        }
        let n = targets.count
        return targets[((i + delta) % n + n) % n]
    }

    /// Cmd+J / Cmd+Shift+J. Opens through `openInFocusedPane`, so a target
    /// already showing in another pane moves the focus there instead.
    func jumpToAttentionSession(delta: Int) {
        let current: UUID? = {
            if case .session(let id) = focusedPane?.content { return id }
            return nil
        }()
        let justCleared = current.flatMap { id in
            lastUnreadClear.flatMap { $0.ids.contains(id) && Date().timeIntervalSince($0.at) < Self.unreadClearGrace ? id : nil }
        }
        guard let target = Self.nextAttentionTarget(attentionSessionIds(keeping: justCleared), current: current, delta: delta),
              target != current else { return }
        openInFocusedPane(target)
    }

    /// Replace focused pane's content with the launcher. Used by Cmd+Shift+N, and
    /// by Cmd+N when a pane exists; no-pane Cmd+N routes through select(.launcher).
    func openLauncherInFocusedPane() {
        if panes.isEmpty {
            selection = .launcher
            return
        }
        if !launcherIsOnScreen { lastSessionFailure = nil }
        panes[focusedPaneIndex].content = .launcher
        syncSelectionToFocusedPane()
    }

    /// Cmd+Shift+N: Cmd+N's launcher, on No folder.
    func openLauncherWithoutFolder() {
        NoFolder.prepare()
        openLauncherInFocusedPane()
        launcherWantsNoFolder = true
    }

    /// True once, for the focused launcher: every launcher on screen sees the flag.
    func takeNoFolderRequest(launcherPane paneId: PaneSlot.ID?) -> Bool {
        guard launcherWantsNoFolder, focusedPane?.id == paneId else { return false }
        launcherWantsNoFolder = false
        return true
    }

    /// Append a new pane for `sessionId`. Returns false if bounced (already
    /// in a pane — caller should visually flash the existing pane — or cap
    /// reached — caller should show the cap-reached hint).
    @discardableResult
    func openInNewPane(_ sessionId: OpenSession.ID) -> Bool {
        guard openSessions.contains(where: { $0.id == sessionId }) else { return false }
        if let existing = paneIndex(forSession: sessionId) {
            focusedPaneIndex = existing
            selection = .session(sessionId)
            return false
        }
        guard panes.count < Self.paneAbsoluteCap else { return false }
        // Freeze the existing panes at their actual on-screen widths before
        // appending. Otherwise WeightedPaneLayout's ratio math redistributes
        // detail-column space equally by weight, visibly shrinking the
        // existing pane(s) before the sizer grows the window.
        normalizePaneWeightsToVisualWidths()
        let width = focusedPane?.preferredWidth ?? Self.paneDefaultWidth
        panes.append(PaneSlot(content: .session(sessionId), preferredWidth: width))
        startIfDormant(sessionId)
        // Sort the new pane to where its ROW already sits, rather than moving
        // the row to the right end where the append put it. This is the one
        // assignment route where the user aimed at the row (Cmd+click on a
        // sidebar row) instead of at a pane, so the row is what holds still —
        // Cmd+clicking the top row puts its pane on the far left.
        //
        // A no-op for a freshly-opened session, which `openNew` appended to the
        // bottom of the rows just before this: last row, last pane, already in
        // agreement.
        syncPaneOrderToRows()
        // Read the index back: the sort may have moved this pane off the end.
        focusedPaneIndex = paneIndex(forSession: sessionId) ?? panes.count - 1
        selection = .session(sessionId)
        if let session = openSessions.first(where: { $0.id == sessionId }) {
            lastActiveResumeId = session.resumeId
            SessionStorePersistence.saveLastActiveResumeId(session.resumeId)
        }
        schedulePaneResize()
        return true
    }

    /// Append a new launcher pane. Returns false only when the cap is reached.
    @discardableResult
    func openLauncherInNewPane() -> Bool {
        guard panes.count < Self.paneAbsoluteCap else { return false }
        if !launcherIsOnScreen { lastSessionFailure = nil }
        normalizePaneWeightsToVisualWidths()
        let width = focusedPane?.preferredWidth ?? Self.paneDefaultWidth
        panes.append(PaneSlot(content: .launcher, preferredWidth: width))
        focusedPaneIndex = panes.count - 1
        selection = .launcher
        schedulePaneResize()
        return true
    }

    /// Whether the pane at `index` offers a close X. A lone session pane
    /// does: closing it empties the strip, which `Detail` renders as the
    /// launcher. A lone launcher pane does not — closing it would land on
    /// the same launcher.
    func paneShowsCloseButton(at index: Int) -> Bool {
        guard panes.indices.contains(index) else { return false }
        if panes.count > 1 { return true }
        if case .session = panes[index].content { return true }
        return false
    }

    /// Close the pane at `index`. Focus shifts to the left neighbor (or 0
    /// if the closed pane was leftmost). The underlying OpenSession stays
    /// in openSessions — closing a pane does not close the session.
    func closePane(at index: Int) {
        guard panes.indices.contains(index) else { return }
        // Freeze surviving panes at their actual on-screen widths before
        // removal — the sizer below sums preferredWidth as absolute pt,
        // and after a manual window resize the stored weights are stale
        // (window would jump to the pre-resize widths otherwise).
        normalizePaneWeightsToVisualWidths()
        let wasFocused = index == focusedPaneIndex
        let removed = panes.remove(at: index)
        // A daemon or mirror session left with no pane is detached, so its daemon can reap it.
        if case .session(let id) = removed.content,
           let session = openSessions.first(where: { $0.id == id }),
           session.isDaemonHosted || session.origin.mirrorTarget != nil,
           !panes.contains(where: { if case .session(let other) = $0.content { return other == id }; return false }) {
            detachDaemonSession(session)
        }
        if panes.isEmpty {
            focusedPaneIndex = 0
            selection = .launcher
            schedulePaneResize()
            return
        }
        if wasFocused {
            focusedPaneIndex = max(0, min(index - 1, panes.count - 1))
        } else if index < focusedPaneIndex {
            focusedPaneIndex -= 1
        }
        syncSelectionToFocusedPane()
        schedulePaneResize()
        // Hand keyboard first-responder to the surviving pane's webview so
        // the user can keep typing without a click. Both triggers reach here
        // with first responder still on the CLOSING pane's webview, about to
        // be torn down — Cmd+W's monitor consumes the keyDown and the close
        // X's consumes the mouse-down, so neither ever hands it to a button
        // or to the window on the way in. Without this handoff the surviving
        // webview stays visually highlighted but keystrokes beep. It is a
        // no-op whenever the surviving focused pane's webview already holds
        // first responder, and for every launcher-pane survivor.
        makeFocusedPaneKeyResponder()
    }

    /// Bypasses the divider-drag floor. Used only by PaneWindowSizer's
    /// equal-share fallback where the mathematics might land just under
    /// 100 pt on tiny screens.
    func forceSetPaneWidth(at index: Int, to width: CGFloat) {
        guard panes.indices.contains(index) else { return }
        panes[index].preferredWidth = max(1, width)
    }

    /// Move focus by delta. wrap=true (default) → Cmd+Opt+← from leftmost
    /// jumps to rightmost, and vice versa. No-op when panes has 0 or 1.
    func moveFocus(delta: Int, wrap: Bool = true) {
        guard panes.count > 1 else { return }
        let n = panes.count
        let raw = focusedPaneIndex + delta
        let next = wrap ? ((raw % n) + n) % n : max(0, min(n - 1, raw))
        focusedPaneIndex = next
        syncSelectionToFocusedPane()
        makeFocusedPaneKeyResponder()
    }

    /// Update two adjacent panes' preferred widths from a divider drag.
    /// Sum is preserved; values below the floor snap up and the overflow
    /// is reflected onto the other side.
    func setAdjacentPaneWidths(leftIndex: Int, leftWidth: CGFloat, rightWidth: CGFloat) {
        let rightIndex = leftIndex + 1
        guard panes.indices.contains(leftIndex), panes.indices.contains(rightIndex) else { return }
        let floor = Self.paneMinDragWidth
        let sum = leftWidth + rightWidth
        // Both sides need floor; if the sum can't afford both, reject the whole write.
        guard sum >= 2 * floor else {
            logger.warning("setAdjacentPaneWidths: sum \(sum) below 2*floor (\(2 * floor)); rejecting")
            return
        }
        let clampedLeft = min(max(floor, leftWidth), sum - floor)
        let clampedRight = sum - clampedLeft
        panes[leftIndex].preferredWidth = clampedLeft
        panes[rightIndex].preferredWidth = clampedRight
    }

    /// Called by closeSession(_:) after the session is removed from
    /// openSessions. Drops any pane pointing at the closed session.
    /// Does NOT mutate `selection` — `closeSession` derives it from the
    /// surviving focused pane (or falls back to openSessions order when
    /// panes went empty).
    private func removePanesForClosedSession(_ id: OpenSession.ID) {
        let matching = panes.enumerated().compactMap { (i, slot) -> Int? in
            if case .session(let sid) = slot.content, sid == id { return i } else { return nil }
        }
        guard !matching.isEmpty else { return }
        // Same rationale as closePane: sync weights to visual widths before
        // the sizer sums the survivors into the new window width.
        normalizePaneWeightsToVisualWidths()
        for idx in matching.reversed() {
            let wasFocused = idx == focusedPaneIndex
            panes.remove(at: idx)
            if panes.isEmpty { focusedPaneIndex = 0 }
            else if wasFocused { focusedPaneIndex = max(0, min(idx - 1, panes.count - 1)) }
            else if idx < focusedPaneIndex { focusedPaneIndex -= 1 }
        }
        schedulePaneResize()
    }

    // MARK: - Launch restore

    /// True when a session pane survives this quit on its own — a daemon or mirror session —
    /// so the layout is worth saving even with no shim running here.
    var hasPanedSessionOutlivingQuit: Bool {
        panes.contains { pane in
            guard case .session(let id) = pane.content,
                  let open = openSessions.first(where: { $0.id == id }) else { return false }
            return open.isDaemonHosted || open.origin.mirrorTarget != nil
        }
    }

    /// The origin a snapshot records for `open`.
    private static func restoreOrigin(for open: OpenSession) -> SessionRestoreSnapshot.Session.Origin {
        switch open.origin {
        case .local(let url):
            return .local(path: url.path)
        case .remote(let host, let path):
            return .remote(host: host, path: path.path)
        case .teleportedFrom(let cloudId, let path):
            return .teleported(cloudSessionId: cloudId, path: path.path)
        case .mirror(let machineId, let host, let port):
            return .mirror(machineId: machineId, machineName: open.statusBar.mirrorMachine, host: host, port: port)
        }
    }

    /// Snapshot the sidebar's open block and the pane strip for quit-time
    /// persistence. **Every** open session is captured, in `openSessions`
    /// order — that is the order the open block's SESSION rows are drawn in,
    /// top to bottom, and restoring it is the reason sessions are emitted
    /// from `openSessions` rather than walked out of `panes`. Two things that
    /// order does not cover: `.launcher` rows are interleaved into the block
    /// afterwards from `panes` (and are captured from `panes` too), and the
    /// sidebar filter can hide open rows without reordering them. See
    /// `SessionRestoreSnapshot`.
    func captureRestoreSnapshot() -> SessionRestoreSnapshot {
        // preferredWidth is a weight until this runs; the snapshot stores
        // absolute pt measured against the live window.
        normalizePaneWeightsToVisualWidths()

        var sessions: [SessionRestoreSnapshot.Session] = []
        var seenResumeIds = Set<String>()
        // Dedupe by resumeId: `SessionRestoreSnapshot.sanitized`'s doc asserts
        // "capture cannot emit a duplicate", and this clause is the whole
        // reason that holds. A mirror never shadows a local session with the same id.
        let localIds = Set(openSessions.filter { $0.origin.mirrorTarget == nil }.map(\.resumeId))
        func shadowed(_ open: OpenSession) -> Bool { open.origin.mirrorTarget != nil && localIds.contains(open.resumeId) }
        for open in openSessions where !shadowed(open) {
            let origin = Self.restoreOrigin(for: open)
            guard seenResumeIds.insert(open.resumeId).inserted else { continue }
            sessions.append(SessionRestoreSnapshot.Session(
                resumeId: open.resumeId,
                title: open.title,
                project: open.project,
                origin: origin,
                permissionMode: open.permissionMode,
                model: open.model,
                effortLevel: open.effortLevel,
                providerId: open.customApi?.id,
                accountId: open.claudeAccount?.id,
                lastActiveAt: open.lastActiveAt,
                resumeIdIsExistingTranscript: open.resumeIdIsExistingTranscript
            ))
        }

        var panesOut: [SessionRestoreSnapshot.Pane] = []
        // Silently skipping a missing session without this would shift focus
        // onto whatever pane slid left into the stored index.
        var droppedBeforeFocus = 0
        for (index, slot) in panes.enumerated() {
            switch slot.content {
            case .launcher:
                panesOut.append(.init(content: .launcher, width: slot.preferredWidth))
            case .session(let id):
                guard let open = openSessions.first(where: { $0.id == id }), !shadowed(open) else {
                    if index < focusedPaneIndex { droppedBeforeFocus += 1 }
                    continue
                }
                panesOut.append(.init(content: .session(resumeId: open.resumeId), width: slot.preferredWidth))
            }
        }

        return SessionRestoreSnapshot(
            sessions: sessions,
            panes: panesOut,
            focusedPaneIndex: focusedPaneIndex - droppedBeforeFocus
        )
    }

    /// Rebuild `openSessions` + `panes` from a quit-time snapshot. This is
    /// where sanitization happens — callers hand over the raw stored blob and
    /// every drop rule is resolved here, so there is exactly one place a
    /// restore can decide something is unusable. The rules are enumerated on
    /// `SessionRestoreSnapshot.sanitized` and deliberately not repeated here;
    /// a copy of that list is a copy that goes stale.
    func applyRestoreSnapshot(_ snapshot: SessionRestoreSnapshot) {
        let clean = snapshot.sanitized(
            paneCap: Self.paneAbsoluteCap,
            sessionIsResumable: SessionRestoreSnapshot.resumableOnDisk
        )
        guard !clean.isEmpty else {
            // The one path where the user clicked a button promising to
            // restore their layout and gets an empty Launcher. `makeRestored`
            // has already consumed the key, so without this line there is no
            // evidence anywhere that a snapshot ever existed — and the
            // reachable causes are environmental (a missing Documents TCC
            // grant makes `fileExists` reject every local cwd, a worktree
            // deleted between quit and launch, a version bump), not bugs the
            // user can see. `notice`, not `info`: `info` lives in an in-memory
            // ring buffer, which is the wrong lifetime for the only trace of
            // a silent failure.
            logger.notice("restore: snapshot held \(snapshot.panes.count) pane(s) / \(snapshot.sessions.count) session(s), none survived sanitize — launching to the Launcher")
            return
        }

        let providers = ModelProviderStore.load()
        // A session a pane will mount gets `.spawning` and its overlay; the
        // rest come back `.dormant` — an open row with no shim, promoted by
        // `startIfDormant` the first time a pane takes it. See
        // `OpenSession.Status.dormant` for why the two cannot be one state.
        let panedResumeIds: Set<String> = Set(clean.panes.compactMap {
            if case .session(let id) = $0.content { return id } else { return nil }
        })
        var byResumeId: [String: OpenSession] = [:]
        var restored: [OpenSession] = []
        for s in clean.sessions {
            let origin: OpenSession.Origin
            switch s.origin {
            case .local(let path):
                origin = .local(URL(fileURLWithPath: path))
            case .remote(let host, let path):
                origin = .remote(host: host, path: URL(fileURLWithPath: path))
            case .teleported(let cloudId, let path):
                origin = .teleportedFrom(cloudSessionId: cloudId, localPath: URL(fileURLWithPath: path))
            case .mirror(let machineId, _, let host, let port):
                // The pairing's current address outranks the stored one, as `attachMirrorPane` reads it.
                let paired = CanopySettings.shared.mirrorPeers[machineId].flatMap(MirrorAccess.parseHostPort)
                origin = .mirror(machineId: machineId, host: paired?.host ?? host, port: paired?.port ?? port)
            }
            let provider = s.providerId.flatMap { id in providers.first { $0.id == id } }
            let account = ClaudeAccountStore.account(id: s.accountId)
            if let id = s.accountId, account == nil {
                logger.warning("restore: account \(id, privacy: .public) no longer exists; \(s.resumeId, privacy: .public) comes back on the default login")
            }
            let open = OpenSession(
                origin: origin,
                resumeId: s.resumeId,
                title: s.title,
                project: s.project,
                status: panedResumeIds.contains(s.resumeId) ? .spawning : .dormant,
                lastActiveAt: s.lastActiveAt,
                permissionMode: Self.clampedPermissionMode(s.permissionMode),
                model: s.model,
                effortLevel: s.effortLevel,
                customApi: provider,
                claudeAccount: account,
                // Carried from the snapshot, NOT asserted here. Asserting
                // `true` was this fix's own first revision and a reviewer
                // found what it broke: a snapshot does not only hold ids the
                // CLI reported. Quit inside the window between the shim
                // starting — which is what arms the quit prompt — and the
                // CLI's first session-id report, and the captured id is still
                // `openNew`'s placeholder. Restoring THAT with `--resume`
                // makes the remote CLI exit 1, so a pane that used to come up
                // fresh (correct, for a session with no transcript) instead
                // fails to start.
                //
                // The state this is still wrong in, named because it stays
                // reachable: a remote transcript deleted between quit and
                // restore. `--resume` is then unresolvable and the pane fails
                // visibly rather than coming up empty — a rare loud failure
                // traded for a common silent one, and the reason
                // `resumableOnDisk` accepting remote sessions unchecked does
                // not settle the question by itself.
                resumeIdIsExistingTranscript: s.resumeIdIsExistingTranscript ?? false
            )
            if case .mirror(let machineId, let machineName, _, _) = s.origin {
                open.statusBar.mirrorMachine = machineName ?? machineId
                // The other Mac may have stopped it while this one was quit; one that still runs it ignores this.
                open.pendingMirrorOpen = .resume
            }
            byResumeId[s.resumeId] = open
            restored.append(open)
        }
        openSessions = restored

        panes = clean.panes.compactMap { pane in
            let content: PaneContent
            switch pane.content {
            case .launcher:
                content = .launcher
            case .session(let resumeId):
                guard let open = byResumeId[resumeId] else { return nil }
                content = .session(open.id)
            }
            return PaneSlot(content: content, preferredWidth: pane.width)
        }

        focusedPaneIndex = min(max(0, clean.focusedPaneIndex), max(0, panes.count - 1))
        syncSelectionToFocusedPane()
        // Do not call schedulePaneResize / normalizePaneWeightsToVisualWidths:
        // the window frame is restored independently from canopy.mainWindowFrame
        // by AppDelegate.configureCanopyWindow, and it is the same frame these
        // widths were measured against — running the sizer would fight it.
        // `notice` so the success and failure lines share a lifetime — a
        // report of "my panes didn't come back" is diagnosable only if both
        // outcomes survive in the log.
        // Count the dormant rows off the sessions themselves rather than as
        // `openSessions.count - panedResumeIds.count`: that subtraction is
        // right only while sanitize guarantees paned ⊆ sessions with one pane
        // per resumeId, and a log line that quietly depends on an invariant
        // two files away is one that will read plausibly while being wrong.
        let dormantCount = restored.count { $0.status == .dormant }
        logger.notice("applyRestoreSnapshot: restored \(self.panes.count) pane(s) / \(self.openSessions.count) session(s) (\(dormantCount) dormant) from \(snapshot.panes.count) pane(s) / \(snapshot.sessions.count) session(s) stored")
    }

    /// Re-apply the bypass-permissions opt-in to a mode that came from disk.
    ///
    /// Every other route to a `PermissionMode` already clamps: `CanopySettings`
    /// does it in both `didSet` and `load()` for `defaultPermissionMode`, and
    /// `LauncherView.resolvedPermission` does it for a launcher choice. Restore
    /// is a third route, and the snapshot is plain JSON in UserDefaults — i.e.
    /// exactly the "stale settings paired bypass with a disabled opt-in (manual
    /// edit, downgrade)" case `CanopySettings`' own clamp comment names. Without
    /// this, quitting with a bypass session and then turning the toggle OFF
    /// brings that session back in bypass on the next launch, with the launcher
    /// Picker still hiding the mode.
    private static func clampedPermissionMode(_ mode: PermissionMode) -> PermissionMode {
        guard mode == .bypassPermissions,
              !CanopySettings.shared.allowDangerouslySkipPermissions else { return mode }
        logger.notice("restore: clamping .bypassPermissions → .acceptEdits (opt-in is off)")
        return .acceptEdits
    }

    /// Factory that consumes a quit-time snapshot (if any) and parks it on a
    /// fresh store. The store is returned EMPTY; a snapshot that was found is
    /// applied by `applyPendingRestore()` from the window content's `.task`,
    /// deliberately — see the note at the park site below.
    ///
    /// The consume-before-apply order is load-bearing: a snapshot that crashes
    /// the restore would otherwise be replayed on every launch forever, and
    /// each replay tries to spawn a shim per PANED session (the unpaned ones
    /// come back `.dormant` and spawn nothing).
    ///
    /// This is a factory instead of work
    /// inside `init()` because `_SidebarLogicProbe` constructs bare
    /// `SessionStore()`s all over, and restoring inside `init` would contaminate
    /// every one of those with the developer's real saved layout.
    static func makeRestored() -> SessionStore {
        let store = SessionStore()
        // The probe decides whether to run in `applicationDidFinishLaunching`,
        // which is AFTER this `@State` initializer. Without this guard a local
        // `CANOPY_RUN_LOGIC_PROBE=1` run consumes the developer's real saved
        // layout — the key is one-shot by design — and spawns its sessions'
        // shims and CLIs, all before a single assertion has executed. The
        // factory alone does not insulate the probe; only this does.
        // `#if DEBUG` to match the thing it protects: `_SidebarLogicProbe` is
        // `#if DEBUG` at file scope, so a Release build has no probe to
        // insulate and must never let a stale `CANOPY_RUN_LOGIC_PROBE=1`
        // export in a terminal skip a real user's restore.
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CANOPY_RUN_LOGIC_PROBE"] != "1" else {
            return store
        }
        #endif
        guard let snapshot = SessionStorePersistence.loadRestoreSnapshot() else {
            return store
        }
        SessionStorePersistence.clearRestoreSnapshot()
        // Parked here and applied from the window content's `.task` in
        // `CanopyApp` (`applyPendingRestore`), NOT inline — the store must
        // still be EMPTY at the first render of the initial window, and the
        // anchor for "after the first render" is the view appearing, not a
        // queue drain.
        //
        // Symptom when the first render sees a non-empty `panes`, measured
        // on macOS 26.6: the `NavigationSplitView` sidebar-toggle button is
        // hit and fires — its accessibility label flips between "Show
        // Sidebar" and "Hide Sidebar" — but the split view never moves in
        // response to it, for as long as that window is up. Cmd+Opt+S and
        // the View menu item keep working. On macOS 27.0 the same state ALSO
        // draws the button in the wrong place: 56 pt right of the sidebar's
        // trailing edge, i.e. over the first pane's header (measured via AX
        // at a 259 pt sidebar: x=271 instead of x=215, window-relative).
        // WHY the paths differ was NOT established; do not build on a
        // mechanism here, there isn't one.
        //
        // The anchor used to be `DispatchQueue.main.async` from this
        // `@State` initializer, measured on 26.6 to land after the first
        // render. On 27.0 it lands BEFORE it — logged `Detail.body` with
        // `panes.count`: the drain applied the snapshot ~50 ms ahead of the
        // first body evaluation, which then saw `panes=1`, and the button
        // came up misplaced and dead on 2/2 restore launches. With the apply
        // in `.task`, the first body evaluation sees `panes=0`, the apply
        // follows ~120 ms later, and the button sits in the sidebar and
        // collapses/expands normally (2/2). `.task` is tied to the view
        // appearing, so it cannot run ahead of the render the way a drain
        // can. Whether the window has become main by then does not matter:
        // the apply now runs before `configureCanopyWindow` and is still
        // healthy.
        //
        // Bisected against a working baseline on 26.6 rather than guessed.
        // Healthy when panes are opened after launch (0/1/2/4 panes, after a
        // divider drag, after Cmd+Opt+S) and broken by a restore launch
        // carrying as few as ONE pane — so pane count is not the variable.
        // The three heals tried, all of which failed, are a window resize, a
        // pane close, and dropping back to one pane.
        //
        // It is the LAUNCH that matters, not first-render-with-panes in
        // general. Measured on 26.6: destroy the window with panes still
        // non-empty (a launcher pane, so `ShimProcess.hasActiveSession` is
        // false and Cmd+Shift+W closes rather than hides) and re-create it
        // with Cmd+0, and that fresh window's toggle collapses AND expands
        // normally — twice, in both directions — even though `panes` was
        // already populated at its own first render. So a later scene
        // instance is fine and only the initial one is poisoned; what
        // actually distinguishes them is unidentified. (`.task` fires again
        // for that re-created window; `applyPendingRestore` is a no-op by
        // then.)
        //
        // Two other fixes were built and measured and BOTH failed, so don't
        // re-try them: passing an explicit `columnVisibility:` binding to the
        // NavigationSplitView (the toggle writes the binding and SwiftUI still
        // ignores it), and shrinking `WeightedPaneLayout.sizeThatFits`'s
        // nil-proposal fallback so the detail column stops reporting a wide
        // ideal width. Several minimal repro builds all toggle fine, including
        // one that rendered four panes at its OWN first render out of a custom
        // `Layout` with `.ignoresSafeArea(edges: .top)` children, WKWebViews,
        // `.toolbar(removing: .title)`, `.windowStyle(.hiddenTitleBar)` and
        // `.navigationSplitViewStyle(.balanced)`. Other builds carried a
        // Canopy-shaped sidebar or the window delegate proxy, but no single
        // build combined everything — so this narrows the suspects, it does
        // not eliminate them.
        //
        // To re-check on a newer macOS without a GUI: plant a snapshot into
        // the Debug build's defaults (`canopy.sessionRestore.v1`, see
        // Session Management in CLAUDE.md), `open -n` the app, and compare
        // the toolbar button's AX frame with the `AXSplitter`'s x — healthy
        // is button.maxX == splitter.x - 4. Then AXPress the button and
        // check the splitter moved.
        //
        // The cost is not just a frame. `panes.isEmpty` renders
        // `DetailLauncher`, so a restore launch runs launcher startup work:
        // `LauncherView.onAppear` starts a detached `loadAllSessions()` scan
        // and a marketplace query. A snapshot holding a launcher pane paid
        // that anyway.
        //
        // Safe because nothing else writes what the restore assigns in that
        // window — `openSessions`, `panes`, `focusedPaneIndex`, `selection`,
        // and `lastActiveResumeId` (which it also persists) — and
        // `applyRestoreSnapshot` assigns them wholesale rather than merging.
        store.pendingRestore = snapshot
        return store
    }

    /// A snapshot `makeRestored()` found but has not applied yet. Consumed by
    /// `applyPendingRestore()`.
    @ObservationIgnored private var pendingRestore: SessionRestoreSnapshot?

    /// Applies the snapshot `makeRestored()` parked, once. Called from the
    /// window content's `.task` in `CanopyApp`, i.e. after the first render —
    /// which is the whole point, see the note in `makeRestored()`. A second
    /// call (a re-created window runs the `.task` again) is a no-op.
    func applyPendingRestore() {
        guard let snapshot = pendingRestore else { return }
        pendingRestore = nil
        applyRestoreSnapshot(snapshot)
    }

    #if DEBUG
    /// Probe-only seeding helper. `openSessions` is `private(set)` (setter
    /// file-private), so `_SidebarLogicProbe` cannot assign it directly.
    func _probeSeedOpenSessions(_ sessions: [OpenSession]) {
        openSessions = sessions
    }

    func _probeSeedRecents(_ entries: [SessionEntry]) {
        recents = entries
    }

    func _probeSeedSearchIndex(_ entries: [SessionEntry]) {
        searchIndex = entries
    }

    func _probeSeedCloud(_ sessions: [RemoteSession]) {
        cloud = sessions
    }

    /// Probe-only: park a snapshot the way `makeRestored()` does, without
    /// going through UserDefaults (which the probe guard in `makeRestored`
    /// refuses to read on purpose).
    func _probeParkPendingRestore(_ snapshot: SessionRestoreSnapshot) {
        pendingRestore = snapshot
    }
    #endif
}

extension SessionStore.HeadlessOptions {
    /// Ids from the wire resolved to this Mac's providers and logins. An id this
    /// Mac does not know falls back to its own choice rather than refusing.
    init(_ wire: NewSessionOptions) {
        self.init(model: wire.model, effort: wire.effort, permissionMode: wire.permissionMode,
                  initialPrompt: wire.promptText, promptImages: wire.promptImages.compactMap(LaunchImage.fromWire),
                  settledTitle: wire.settledTitle,
                  provider: wire.providerId.flatMap { id in ModelProviderStore.load().first { $0.id == id } },
                  account: wire.accountId.flatMap { ClaudeAccountStore.account(id: $0) },
                  coordinator: wire.coordinator)
    }
}
