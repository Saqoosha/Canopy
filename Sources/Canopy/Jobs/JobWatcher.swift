import Foundation
import os

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "JobWatcher")

/// A job as `canopyctl job watch` registers it. Keyed by the session's `resumeId`,
/// which survives a daemon restart, and `jobId`.
struct JobSpec: Codable, Equatable {
    static let labelLimit = 60
    static let idLimit = 40
    /// Jobs one session may hold; a registration past it is refused.
    static let perSessionLimit = 16

    let resumeId: String
    let label: String
    /// Prints `N/M`, or with `total`, a count. Nil registers an uncounted job, which shows
    /// as running until `job done`.
    let probe: String?
    /// Run the probe over ssh on this host; nil runs it here.
    let host: String?
    let total: Int?
    let interval: TimeInterval
    let stallMinutes: Double?
    /// Also start a turn in the session when the job finishes or stalls. Nil (a registration from
    /// before the field) reads as false.
    var wake: Bool? = nil
    /// `--id`; nil (a registration from before the field, or none given) is the session's
    /// one unnamed job, which a new unnamed registration replaces.
    var jobId: String? = nil
    /// Registered by Canopy for a background subagent, not by `canopyctl`: no push, no wake,
    /// and it does not outlive the daemon, whose restart ends the CLI that ran the agent.
    var agent: Bool? = nil

    var id: String { jobId ?? "" }
    var isAgent: Bool { agent == true }

    /// The job id of a background subagent's job, from its Agent `tool_use` id.
    static func agentJobId(toolUseId: String) -> String {
        return agentIdPrefix + String(toolUseId.replacingOccurrences(of: "toolu_", with: "")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(idLimit - agentIdPrefix.count))
    }
    static let agentIdPrefix = "agent-"
    var key: String { Self.key(resumeId: resumeId, id: id) }

    /// The watcher's key: a session's jobs are told apart by id. `isValidId` keeps a newline out of an id.
    static func key(resumeId: String, id: String) -> String { resumeId + "\n" + id }

    /// Letters, digits, `.`, `_` and `-`: it is typed on a command line.
    static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= idLimit && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// A host name or `user@host`: never an ssh option (`-oProxyCommand=…`) or several words.
    static func isValidHost(_ host: String) -> Bool {
        !host.isEmpty && !host.hasPrefix("-") && !host.contains { $0.isWhitespace || $0.isNewline || $0.asciiValue.map { $0 < 32 } == true }
    }
}

/// One job's readings. Pure, so the probe can drive it with made-up output.
struct JobTrack: Codable, Equatable {
    /// Unchanged readings older than this are dropped; the reading where the count last
    /// changed is always kept, so a long stall keeps its start.
    static let keepSeconds: TimeInterval = 4 * 3600
    static let sampleLimit = 2000
    /// Between runs of a job whose probe keeps failing. Each ssh retry can raise a
    /// 1Password approval nobody sees, and the 1Password prompt watcher pages for every one.
    static let unknownRetrySeconds: TimeInterval = 15 * 60

    var spec: JobSpec
    var samples: [JobSample] = []
    var failures = 0
    var note: String?
    /// When the probe last ran, so an `unknown` job can back off.
    var lastRun: Date?
    /// The state the last reading produced: a failed reading keeps a stall, and pushes
    /// fire on a change from it, across daemon restarts too.
    var lastState: JobState?
    /// The state (`done` or `stalled`) whose turn has not reached the session yet. Saved, so a
    /// session that is busy, asking, or restarting gets it later.
    var wakePending: JobState?
    /// States whose turn has started: at most one of each per registration.
    var woken: [JobState]?
    /// When `wakePending` was set; the session is held for it from here.
    var wakeOwedAt: Date?
    /// When it was registered. Nil in a track saved before the field.
    var registeredAt: Date?
    /// When its id was first registered, carried over a re-registration: the row's order.
    var firstRegisteredAt: Date?
    /// When `job done` marked an uncounted job finished.
    var finishedAt: Date?

    /// An uncounted job starts `running`, so its `done` is a change that pushes and wakes.
    init(spec: JobSpec, at now: Date = Date()) {
        self.spec = spec
        registeredAt = now
        if spec.probe == nil { lastState = .running }
    }

    /// `job done` on an uncounted job. Returns the state before it; nil when there was nothing
    /// to finish (a counted job, or one already done).
    mutating func markDone(at now: Date) -> JobState? {
        guard spec.probe == nil, finishedAt == nil else { return nil }
        let previous = lastState
        finishedAt = now
        noteWake(from: previous, to: .done, at: now)
        lastState = .done
        return previous
    }

    /// Owes the session a turn on the same transitions that push, if the job asked for one.
    /// A stall that ends before its turn went out is dropped; a failing probe (`unknown`) keeps it.
    mutating func noteWake(from previous: JobState?, to next: JobState, at now: Date) {
        guard spec.wake == true else { return }
        if next == .running || next == .measuring { (wakePending, wakeOwedAt) = (nil, nil) }
        if JobWatcher.shouldPush(from: previous, to: next), !(woken ?? []).contains(next) {
            (wakePending, wakeOwedAt) = (next, now)
        }
    }

    /// Folds one probe run in, with the state it produces. Returns the state before it.
    mutating func read(output: String?, exitStatus: Int32, at now: Date) -> JobState? {
        let previous = lastState
        record(output: output, exitStatus: exitStatus, at: now)
        let state = snapshot(now: now).state
        noteWake(from: previous, to: state, at: now)
        lastState = state
        return previous
    }

    /// `state`'s turn started. A different turn may be owed by now.
    mutating func wakeDelivered(_ state: JobState) {
        woken = (woken ?? []) + [state]
        if wakePending == state { (wakePending, wakeOwedAt) = (nil, nil) }
    }

    /// Whether the owed turn may go out before the next reading. A stall may not: the job can have
    /// moved since the last one. Inside the `unknown` backoff no reading is coming.
    func wakeBeforeReading(now: Date) -> Bool {
        wakePending == .done || (wakePending != nil && !shouldRun(now: now))
    }

    /// False while an `unknown` job is inside its backoff.
    func shouldRun(now: Date) -> Bool {
        guard failures >= JobEstimator.failureLimit, let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= Self.unknownRetrySeconds
    }

    /// Folds one probe run in. Output without a count is a failure, never `done = 0`.
    mutating func record(output: String?, exitStatus: Int32, at now: Date) {
        lastRun = now
        if exitStatus == 0, let output, let count = JobEstimator.parse(output, total: spec.total) {
            samples.append(JobSample(at: now, done: count.done, total: count.total))
            prune(now: now)
            failures = 0
            note = nil
        } else {
            failures += 1
            note = Self.failureNote(output: output, exitStatus: exitStatus, overSSH: spec.host != nil)
        }
    }

    func snapshot(now: Date) -> JobSnapshot {
        var snap: JobSnapshot
        if spec.probe == nil {
            snap = JobSnapshot(label: spec.label, done: 0, total: 0, etaAt: nil,
                               state: finishedAt == nil ? .running : .done, stalledSince: nil)
            snap.uncounted = true
        } else {
            snap = JobEstimator.evaluate(label: spec.label, samples: samples, failures: failures,
                                         now: now, stallMinutes: spec.stallMinutes, previous: lastState)
            // Another job's reading re-snapshots this one: only its own reading may call a stall.
            if snap.state == .stalled, lastState != .stalled, let lastRun, lastRun < now {
                snap = JobEstimator.evaluate(label: spec.label, samples: samples, failures: failures,
                                             now: lastRun, stallMinutes: spec.stallMinutes, previous: lastState)
            }
            snap.note = note
            snap.lastReadingAt = samples.last?.at
        }
        snap.wakeOwedAt = wakeOwedAt
        snap.id = spec.id
        snap.startedAt = registeredAt
        snap.agent = spec.isAgent
        return snap
    }

    private mutating func prune(now: Date) {
        var kept: [JobSample] = []
        for (i, sample) in samples.enumerated() {
            let changed = i == 0 || samples[i - 1].done != sample.done || samples[i - 1].total != sample.total
            if changed || now.timeIntervalSince(sample.at) <= Self.keepSeconds { kept.append(sample) }
        }
        samples = Array(kept.suffix(Self.sampleLimit))
    }

    /// Why a reading is missing, for the hover and `job list`: the cause, then the probe's last
    /// stdout line (stderr is not kept; see `runSync`).
    static func failureNote(output: String?, exitStatus: Int32, overSSH: Bool) -> String {
        let line = output?.split(whereSeparator: \.isNewline).last.map { String($0.prefix(80)) }
        switch exitStatus {
        case JobWatcher.timedOut:
            return overSSH ? "ssh が応答しない（1Password の承認待ちかも）" : "30 秒で終わらない"
        case JobWatcher.launchFailed: return "起動できない"
        case JobWatcher.tooMuchOutput: return "出力が多すぎる"
        case 0: return overSSH || line != nil ? "出力に数が無い" : "出力が空"
        case 255 where overSSH: return "ssh の接続か認証に失敗" + (line.map { ": \($0)" } ?? "")
        default: return "exit \(exitStatus)" + (line.map { ": \($0)" } ?? "")
        }
    }
}

/// Runs each registered job's probe on a timer in canopyd and writes the
/// result to `OpenSession.jobs`, which `session_state` and the roster carry.
@MainActor
final class JobWatcher {
    static let shared = JobWatcher()

    static let probeTimeout: TimeInterval = 30
    /// A registration whose session has not been open for this long is dropped. Long
    /// enough that a daemon restart, which reopens sessions after this restores, keeps it.
    static let orphanSeconds: TimeInterval = 15 * 60

    private weak var store: SessionStore?
    private var tracks: [String: JobTrack] = [:]
    private var timers: [String: Timer] = [:]
    private var running: Set<String> = []
    private var missingSince: [String: Date] = [:]
    /// Bumped by every registration and never reset, so a probe started for an earlier
    /// registration of the same key cannot land in the new one.
    private var generations: [String: Int] = [:]
    private var wakeRetrying: Set<String> = []

    private var persistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy/jobs-\(Bundle.main.bundleIdentifier ?? "Canopy").json")
    }

    /// Restores saved jobs. Called once by the daemon. A file that cannot be read is moved aside
    /// and logged rather than silently replaced by the next save.
    func start(store: SessionStore) {
        self.store = store
        guard FileManager.default.fileExists(atPath: persistURL.path) else { return }
        do {
            let saved = try JSONDecoder().decode([JobTrack].self, from: Data(contentsOf: persistURL))
            let kept = Self.persistable(saved)
            for track in kept {
                tracks[track.spec.key] = track
                schedule(track.spec.key, interval: track.spec.interval)
            }
            logger.notice("restored \(kept.count) job(s)")
        } catch {
            let aside = persistURL.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: persistURL, to: aside)
            logger.error("jobs file unreadable, moved to \(aside.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Registers `spec`, replacing a job of the same session and id. Nil when the session
    /// already holds `JobSpec.perSessionLimit` other jobs.
    func watch(_ spec: JobSpec) -> JobSnapshot? {
        let key = spec.key
        guard let next = Self.registering(spec, into: tracks, at: Date()) else { return nil }
        for gone in Set(tracks.keys).subtracting(next.keys) { drop(gone) }
        tracks = next
        generations[key, default: 0] += 1
        missingSince[key] = nil
        save()
        schedule(key, interval: spec.interval)
        publish(spec.resumeId)
        return tracks[key]!.snapshot(now: Date())
    }

    /// Clears the job `id`, or with nil every job of the session. Whether any was there.
    @discardableResult
    func clear(resumeId: String, id: String? = nil) -> Bool {
        let keys = Self.keys(of: tracks, resumeId: resumeId, id: id)
        for key in keys { drop(key) }
        guard !keys.isEmpty else { return false }
        save()
        publish(resumeId)
        return true
    }

    /// `job done` for an uncounted job.
    /// Nil when the session has no job `id`; the snapshot unchanged when it is counted or done.
    func markDone(resumeId: String, id: String) -> JobSnapshot? {
        let key = JobSpec.key(resumeId: resumeId, id: id)
        guard var track = tracks[key] else { return nil }
        let previous = track.markDone(at: Date())
        tracks[key] = track
        let snap = track.snapshot(now: Date())
        guard previous != nil else { return snap }
        save()
        publish(resumeId)
        notify(key, from: previous, to: snap)
        deliverWake(key)
        return snap
    }

    /// Whether this process keeps the jobs (the daemon).
    var isStarted: Bool { store != nil }

    /// Makes the session's subagent jobs match the background agents now running: registers the
    /// new ones as uncounted jobs and marks the ones that ended done, without a push. A done one
    /// stays only while another job of the session is going (`spentAgentKeys`).
    func syncAgents(resumeId: String, running: [(toolUseId: String, label: String)]) {
        let plan = Self.agentSync(tracks, resumeId: resumeId, running: running)
        // Finish first: a finished job is pruned by the next registration, which frees its slot.
        for id in plan.finish { _ = markDone(resumeId: resumeId, id: id) }
        for spec in plan.register where watch(spec) == nil {
            logger.notice("agent job not shown: session \(resumeId.prefix(8), privacy: .public) holds \(JobSpec.perSessionLimit, privacy: .public) jobs")
        }
        publish(resumeId)
    }

    /// The jobs the jobs file keeps and restores: not agent jobs, whose CLI dies with the daemon.
    nonisolated static func persistable(_ tracks: [JobTrack]) -> [JobTrack] { tracks.filter { !$0.spec.isAgent } }

    /// What `syncAgents` changes: the specs to register, and the ids of agent jobs to mark done.
    nonisolated static func agentSync(_ tracks: [String: JobTrack], resumeId: String,
                                      running: [(toolUseId: String, label: String)]) -> (register: [JobSpec], finish: [String]) {
        let mine = tracks.values.filter { $0.spec.resumeId == resumeId && $0.spec.isAgent }
        let live = Set(running.map { JobSpec.agentJobId(toolUseId: $0.toolUseId) })
        let known = Set(mine.map(\.spec.id))
        let register = running.filter { !known.contains(JobSpec.agentJobId(toolUseId: $0.toolUseId)) }.map {
            JobSpec(resumeId: resumeId, label: String($0.label.prefix(JobSpec.labelLimit)), probe: nil, host: nil,
                    total: nil, interval: 150, stallMinutes: nil, wake: false,
                    jobId: JobSpec.agentJobId(toolUseId: $0.toolUseId), agent: true)
        }
        let finish = mine.filter { !live.contains($0.spec.id) && $0.lastState != .done }.map(\.spec.id).sorted()
        return (register, finish)
    }

    /// A session's jobs, in the order they were registered.
    func snapshots(resumeId: String) -> [JobSnapshot] {
        let now = Date()
        return Self.ordered(tracks, resumeId: resumeId).map { $0.snapshot(now: now) }
    }

    // MARK: Pure rules over the tracks

    /// The tracks after registering `spec`, or nil when the session is full. A job of the same id is
    /// replaced and keeps its place in the row. The session's finished jobs that owe no turn are
    /// dropped first, seen or not: their push has gone, and a new job should not bring their bars back.
    nonisolated static func registering(_ spec: JobSpec, into tracks: [String: JobTrack], at now: Date) -> [String: JobTrack]? {
        var next = tracks.filter { key, track in
            key == spec.key || track.spec.resumeId != spec.resumeId || track.lastState != .done || track.wakePending != nil
                || (spec.isAgent && !track.spec.isAgent)  // an agent starting must not take a canopyctl job's done bar
        }
        if next[spec.key] == nil, next.values.filter({ $0.spec.resumeId == spec.resumeId }).count >= JobSpec.perSessionLimit {
            return nil
        }
        var track = JobTrack(spec: spec, at: now)
        track.firstRegisteredAt = next[spec.key].map { $0.firstRegisteredAt ?? $0.registeredAt } ?? now
        next[spec.key] = track
        return next
    }

    /// The keys `clear` removes: the job `id`, or with nil every job of the session.
    nonisolated static func keys(of tracks: [String: JobTrack], resumeId: String, id: String?) -> [String] {
        tracks.filter { $0.value.spec.resumeId == resumeId && (id == nil || $0.value.spec.id == id) }.map(\.key)
    }

    /// A session's tracks in the order they were first registered.
    nonisolated static func ordered(_ tracks: [String: JobTrack], resumeId: String) -> [JobTrack] {
        tracks.values.filter { $0.spec.resumeId == resumeId }
            .sorted { ($0.firstRegisteredAt ?? $0.registeredAt ?? .distantPast, $0.spec.id)
                < ($1.firstRegisteredAt ?? $1.registeredAt ?? .distantPast, $1.spec.id) }
    }

    /// The agent jobs to drop: all of the session's once none of its jobs is still going. The
    /// CLI reports an agent's end in a turn of its own, so a done bar would add nothing.
    nonisolated static func spentAgentKeys(_ tracks: [String: JobTrack], resumeId: String) -> [String] {
        let mine = tracks.filter { $0.value.spec.resumeId == resumeId }
        guard mine.values.allSatisfy({ $0.lastState == .done }) else { return [] }
        return mine.filter { $0.value.spec.isAgent }.map(\.key)
    }

    /// Drops the session's spent agent jobs, then writes its jobs to its row, when it is open
    /// and they changed.
    private func publish(_ resumeId: String) {
        for key in Self.spentAgentKeys(tracks, resumeId: resumeId) { drop(key) }
        guard let session = session(resumeId) else { return }
        let jobs = snapshots(resumeId: resumeId)
        if session.jobs != jobs { session.jobs = jobs }
    }

    private func drop(_ key: String) {
        tracks.removeValue(forKey: key)
        timers.removeValue(forKey: key)?.invalidate()
        missingSince[key] = nil
    }

    // MARK: Probe command

    static func command(for spec: JobSpec) -> [String] {
        // pipefail: `ls missing | wc -l` prints 0 and would otherwise read as a count.
        let probe = spec.probe ?? ""
        guard let host = spec.host else { return ["/bin/sh", "-c", "set -o pipefail; " + probe] }
        let cm = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/cm").path
        return ["/usr/bin/ssh",
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                "-o", "ControlMaster=auto", "-o", "ControlPath=\(cm)/%r@%h:%p", "-o", "ControlPersist=10m",
                "--", host, probe]
    }

    /// The agent socket the sessions' ssh uses: Claude Code reads it from settings.json's
    /// `env`, which canopyd's own environment never sees.
    static func sshAuthSock(settingsJSON: Data?, fallback: String?) -> String? {
        let object = settingsJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let env = object?["env"] as? [String: Any]
        return (env?["SSH_AUTH_SOCK"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }

    // MARK: Running

    /// An uncounted job runs no probe; its timer only drops it once its session is gone and sends
    /// an owed turn.
    private func schedule(_ key: String, interval: TimeInterval) {
        timers.removeValue(forKey: key)?.invalidate()
        timers[key] = Timer.scheduledTimer(withTimeInterval: max(interval, 30), repeats: true) { _ in
            MainActor.assumeIsolated { JobWatcher.shared.tick(key) }
        }
        tick(key)
    }

    private func tick(_ key: String) {
        guard let track = tracks[key], !running.contains(key) else { return }
        let resumeId = track.spec.resumeId
        // A closed session's job goes first, finished or backing off included.
        guard let session = session(resumeId) else {
            let since = missingSince[key] ?? Date()
            missingSince[key] = since
            if Date().timeIntervalSince(since) > Self.orphanSeconds {
                logger.notice("job dropped: session \(resumeId.prefix(8), privacy: .public) gone, id '\(track.spec.id, privacy: .public)', state \(track.lastState?.rawValue ?? "-", privacy: .public), owed \(track.wakePending?.rawValue ?? "-", privacy: .public)")
                drop(key)
                save()
            }
            return
        }
        missingSince[key] = nil
        // A session reopened after a daemon restart has no jobs until its next reading; the
        // reaper's hold needs them now.
        if session.jobs.isEmpty { publish(resumeId) }
        if track.wakeBeforeReading(now: Date()) { deliverWake(key) }
        // A finished count will not move again: keep the job for the row, stop asking.
        guard track.spec.probe != nil, track.lastState != .done, track.shouldRun(now: Date()) else { return }
        running.insert(key)
        let argv = Self.command(for: track.spec)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        let settings = try? Data(contentsOf: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json"))
        if let sock = Self.sshAuthSock(settingsJSON: settings, fallback: env["SSH_AUTH_SOCK"]) { env["SSH_AUTH_SOCK"] = sock }
        if track.spec.host != nil {
            try? FileManager.default.createDirectory(
                at: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/cm"),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let generation = generations[key, default: 0]
        Self.run(argv, env: env, timeout: Self.probeTimeout) { output, status in
            MainActor.assumeIsolated { JobWatcher.shared.finish(key, generation: generation, output: output, status: status) }
        }
    }

    private func finish(_ key: String, generation: Int, output: String?, status: Int32) {
        running.remove(key)
        guard var track = tracks[key] else { return }
        // Re-registered while this probe ran: the reading is the old job's; read the new one now.
        guard generations[key, default: 0] == generation else { tick(key); return }
        let previous = track.read(output: output, exitStatus: status, at: Date())
        tracks[key] = track
        save()
        publish(track.spec.resumeId)
        notify(key, from: previous, to: track.snapshot(now: Date()))
        deliverWake(key)
    }

    /// One push to the phone when a job moves into `done` or `stalled`.
    private func notify(_ key: String, from previous: JobState?, to snap: JobSnapshot) {
        guard let track = tracks[key], let session = session(track.spec.resumeId),
              Self.notifies(track.spec, from: previous, to: snap.state), let text = Self.pushText(snap) else { return }
        RosterNotifier.post(kind: snap.state == .done ? .jobDone : .jobStalled,
                            sessionId: session.id.uuidString, resumeId: session.resumeId,
                            title: text.title, body: text.body, answerable: false,
                            sessionTitle: session.title)
    }

    /// Between tries to send a done job's turn while its session is busy or asking.
    private static let wakeRetrySeconds: TimeInterval = 10

    /// Sends the turn a job owes its session, or leaves it for later. Not through the phone-reply
    /// queue: that queue is dropped when the session restarts.
    private func deliverWake(_ key: String) {
        guard let track = tracks[key], let state = track.wakePending, let session = session(track.spec.resumeId) else { return }
        if state == .done { retryWake(key) }
        guard let shim = session.shim else { return }
        shim.launchHeadlessChannel()
        let generation = generations[key, default: 0]
        guard shim.submitIfIdle(text: Self.wakeText(track.snapshot(now: Date()), reached: state), onStarted: {
            JobWatcher.shared.wakeStarted(key, state: state, generation: generation)
        }) else { return }
        logger.notice("job wake: \(state.rawValue, privacy: .public) sent to \(track.spec.resumeId.prefix(8), privacy: .public)")
    }

    private func wakeStarted(_ key: String, state: JobState, generation: Int) {
        // Re-registered while the turn was starting: that job owes its own.
        guard generations[key, default: 0] == generation, var track = tracks[key] else { return }
        track.wakeDelivered(state)
        tracks[key] = track
        save()
        publish(track.spec.resumeId)
        logger.notice("job wake: \(state.rawValue, privacy: .public) started in \(track.spec.resumeId.prefix(8), privacy: .public)")
    }

    private func retryWake(_ key: String) {
        guard wakeRetrying.insert(key).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeRetrySeconds) {
            MainActor.assumeIsolated {
                JobWatcher.shared.wakeRetrying.remove(key)
                JobWatcher.shared.deliverWake(key)
            }
        }
    }

    /// The bridge mod keeps the Slack gate shut on this prefix (`JOB_WAKE_PREFIX`).
    nonisolated static let wakePrefix = "[Canopy job-watch]"

    /// The turn's text. It arrives as a user message, so it says that nobody typed it.
    nonisolated static func wakeText(_ job: JobSnapshot, reached state: JobState) -> String {
        // One line and no quotes: the label is the session's own text, inside a user message.
        let label = job.label.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: "\"", with: "'")
        let what = state == .done && job.uncounted
            ? "was marked done (`canopyctl job done`). Continue the work that was waiting on it: check the real result first."
            : state == .stalled
            ? "has stopped moving at \(job.done)/\(job.total). Find out whether it is still running. Canopy will not "
                + "report another stall unless you register the job again."
            : "reached \(job.done)/\(job.total). Continue the work that was waiting on it: check the real result first, "
                + "and register the next stage if one remains."
        return "\(wakePrefix) The job \"\(label)\", registered with --wake, \(what) "
            + "Canopy sent this automatically. The user did not type it, and it approves nothing."
    }

    /// A stall, or a probe that keeps failing, holds its session this long; past it the job is
    /// taken as dead.
    nonisolated static let stalledHoldSeconds: TimeInterval = 6 * 3600

    /// An uncounted job has no count to stall on: it holds its session this long from registration.
    nonisolated static let uncountedHoldSeconds: TimeInterval = 24 * 3600

    /// Whether a session's jobs keep the daemon from reaping it: any one that does.
    nonisolated static func holdsSession(_ jobs: [JobSnapshot], now: Date = Date()) -> Bool {
        jobs.contains { holdsSession($0, now: now) }
    }

    /// Whether a job keeps the daemon from reaping its session: one that is measuring or
    /// running, stalled for under `stalledHoldSeconds`, or `unknown` with a good reading in that
    /// time (a short outage, such as an unseen 1Password prompt, must not drop the job). An owed
    /// turn holds in any state, for that time from `wakeOwedAt`; `done` holds only by one. An
    /// uncounted job holds while running, for `uncountedHoldSeconds`.
    nonisolated static func holdsSession(_ job: JobSnapshot?, now: Date = Date()) -> Bool {
        // The CLI running the agent is alive and busy; #487 keeps bg subagents from holding a session.
        guard let job, !job.agent else { return false }
        if let owed = job.wakeOwedAt, now.timeIntervalSince(owed) < stalledHoldSeconds { return true }
        if job.uncounted {
            return job.state == .running && (job.startedAt.map { now.timeIntervalSince($0) < uncountedHoldSeconds } ?? true)
        }
        switch job.state {
        case .measuring, .running: return true
        case .stalled: return job.stalledSince.map { now.timeIntervalSince($0) < stalledHoldSeconds } ?? true
        case .unknown: return job.lastReadingAt.map { now.timeIntervalSince($0) < stalledHoldSeconds } ?? false
        case .done: return false
        }
    }

    /// One push when a job moves into `stalled` or `done`; none on its first reading,
    /// so a re-registered job does not repeat an old push.
    nonisolated static func shouldPush(from previous: JobState?, to next: JobState) -> Bool {
        guard let previous, previous != next else { return false }
        return next == .stalled || next == .done
    }

    /// `shouldPush`, except an agent job never pushes: its report already reaches the session.
    nonisolated static func notifies(_ spec: JobSpec, from previous: JobState?, to next: JobState) -> Bool {
        !spec.isAgent && shouldPush(from: previous, to: next)
    }

    static func pushText(_ job: JobSnapshot) -> (title: String, body: String)? {
        switch job.state {
        case .stalled: return (job.label, "\(job.done)/\(job.total) で止まっている")
        case .done: return (job.label, "完了")
        case .measuring, .running, .unknown: return nil
        }
    }

    /// Runs off the main thread; `completion` is called on the main queue.
    nonisolated private static func run(_ argv: [String], env: [String: String], timeout: TimeInterval,
                                        completion: @escaping @Sendable (String?, Int32) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result = runSync(argv, env: env, timeout: timeout)
            DispatchQueue.main.async { completion(result.output, result.status) }
        }
    }

    /// Statuses `runSync` returns in place of an exit code.
    nonisolated static let timedOut: Int32 = -1
    nonisolated static let launchFailed: Int32 = -2
    nonisolated static let tooMuchOutput: Int32 = -3
    nonisolated static let outputLimit = 1 << 20

    /// Runs `argv` and waits for its stdout pipe to close and then for it to exit, both within
    /// one `timeout`. The pipe can close first (`exec >/dev/null; sleep 600`) or last (a child
    /// left behind holds it after `sh` exits). Past the timeout or `outputLimit`, the process
    /// tree is killed and the read abandoned.
    nonisolated static func runSync(_ argv: [String], env: [String: String], timeout: TimeInterval)
        -> (output: String?, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.environment = env
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        // Not merged into the pipe: a warning after the count would be read as the count.
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + timeout
        do { try process.run() } catch {
            logger.error("probe did not start: \(error.localizedDescription, privacy: .public)")
            return (nil, launchFailed)
        }
        let pid = process.processIdentifier
        // Read now: once sh has exited and been reaped, getpgid fails, yet its group lives on in
        // the children it left behind.
        let group = getpgid(pid)
        let buffer = OSAllocatedUnfairLock(initialState: (data: Data(), overflow: false))
        let closed = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            let stop = buffer.withLock { state -> Bool in
                if chunk.isEmpty { return true }
                state.data.append(chunk)
                if state.data.count > outputLimit { state.overflow = true; return true }
                return false
            }
            if stop { handle.readabilityHandler = nil; closed.signal() }
        }
        let pipeClosed = closed.wait(timeout: deadline) == .success
        let overflow = buffer.withLock { $0.overflow }
        let finished = pipeClosed && (overflow || exited.wait(timeout: deadline) == .success)
        if !finished || overflow {
            reader.readabilityHandler = nil
            killTree(pid, group: group == pid ? group : nil)
            // A process stuck in the kernel (a hung network mount) outlives SIGKILL: give up on it.
            if exited.wait(timeout: .now() + 5) == .timedOut {
                logger.error("probe pid \(pid) did not exit after SIGKILL")
                try? reader.close()
                return (buffer.withLock { String(decoding: $0.data.suffix(64 * 1024), as: UTF8.self) },
                        overflow ? tooMuchOutput : timedOut)
            }
        }
        process.waitUntilExit()
        let output = buffer.withLock { String(decoding: $0.data.suffix(64 * 1024), as: UTF8.self) }
        if overflow { return (output, tooMuchOutput) }
        if !finished { return (output, timedOut) }
        return (output, process.terminationStatus)
    }

    /// Kills `pid`'s descendants (found by parent pid, never by name), then `pid`, then `group`
    /// when the probe led its own, which also reaches children `sh` left behind. Never canopyd's.
    nonisolated private static func killTree(_ pid: pid_t, group: pid_t?) {
        var queue = [pid], all: [pid_t] = []
        while let next = queue.popLast() {
            all.append(next)
            let pgrep = Process()
            pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            pgrep.arguments = ["-P", String(next)]
            let out = Pipe()
            pgrep.standardOutput = out
            pgrep.standardError = FileHandle.nullDevice
            guard (try? pgrep.run()) != nil else { continue }
            pgrep.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            queue += text.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
        }
        for victim in all.reversed() { kill(victim, SIGKILL) }
        if let group { killpg(group, SIGKILL) }
    }

    private func session(_ resumeId: String) -> OpenSession? {
        store?.openSessions.first { $0.resumeId == resumeId }
    }

    private func save() {
        guard isStarted else { return }  // the logic probe must not overwrite the daemon's file
        do {
            let data = try JSONEncoder().encode(Self.persistable(Array(tracks.values)))
            try data.write(to: persistURL, options: .atomic)
            // Probes are commands canopyd runs: no other process should read or edit them.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: persistURL.path)
        } catch {
            logger.error("saving jobs failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
