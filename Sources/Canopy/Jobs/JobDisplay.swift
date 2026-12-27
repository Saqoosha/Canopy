import Foundation

/// How a session's jobs look on a sidebar row: one bar per job under the row, and a
/// summary on the right edge. Colors and the stall's Needs-you group are a
/// display-level override that never writes back to `SessionActivity`; the last job
/// finishing does reach it, through the unread mark (`MacroPadUnreadTracker`).
enum JobDisplay {
    /// `H:mm` today, `tmrw H:mm` tomorrow, `M/d H:mm` after that.
    static func timeLabel(_ eta: Date, now: Date, calendar: Calendar = .current) -> String {
        let h = calendar.component(.hour, from: eta)
        let m = calendar.component(.minute, from: eta)
        let clock = String(format: "%d:%02d", h, m)
        if calendar.isDate(eta, inSameDayAs: now) { return clock }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(eta, inSameDayAs: tomorrow) {
            return "tmrw \(clock)"
        }
        return "\(calendar.component(.month, from: eta))/\(calendar.component(.day, from: eta)) \(clock)"
    }

    /// The job a reader that shows one stands for all of them (the phone, an older Mac): a
    /// stall first, then the earliest finish time, then one still measuring or uncounted, then
    /// one whose probe fails; done only when all are. Ties go to the first registered.
    static func headline(_ jobs: [JobSnapshot]) -> JobSnapshot? {
        func rank(_ job: JobSnapshot) -> Int {
            switch job.state {
            case .stalled: 0
            case .running where job.etaAt != nil: 1
            case .running, .measuring: 2
            case .unknown: 3
            case .done: 4
            }
        }
        return jobs.enumerated().min { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            if ra == 1, let ea = a.element.etaAt, let eb = b.element.etaAt, ea != eb { return ea < eb }
            return a.offset < b.offset
        }?.element
    }

    /// The row's second line. A session that asks or broke keeps its own line (it ranks
    /// above a stall); otherwise a stall shows its count, with its name when the session has
    /// other jobs; otherwise the attention line while the row is in Needs you or Done · unseen.
    static func secondLine(_ activity: SessionActivity, jobs: [JobSnapshot], attentionLine: String?) -> String? {
        if activity != .asking, activity != .error, let job = headline(jobs), job.state == .stalled {
            let line = "stalled at \(job.done)/\(job.total)"
            return jobs.count > 1 ? "\(job.label) \(line)" : line
        }
        return SidebarStatusGroup.showsAttentionLine(activity) ? attentionLine : nil
    }

    /// The session has jobs and every one is done.
    static func allDone(_ jobs: [JobSnapshot]) -> Bool {
        !jobs.isEmpty && jobs.allSatisfy { $0.state == .done }
    }

    /// Whether the row draws its bars and job summary. All jobs done: only until the row
    /// is seen, then the row reads as any other, later turns included.
    static func showsJobs(_ jobs: [JobSnapshot], hasUnseenJobs: Bool) -> Bool {
        !jobs.isEmpty && (hasUnseenJobs || jobs.contains { $0.state != .done })
    }

    /// The row's right edge: top line, optional bottom line, and whether the top is red.
    /// One job shows its own; several show the headline's time over their number.
    static func trailing(_ jobs: [JobSnapshot], now: Date, calendar: Calendar = .current)
        -> (top: String, bottom: String?, isAlert: Bool)? {
        guard let head = headline(jobs) else { return nil }
        guard jobs.count > 1 else { return trailing(head, now: now, calendar: calendar) }
        let count = "\(jobs.count) jobs"
        switch head.state {
        case .stalled:
            let since = head.stalledSince.map { " " + ActivityClock.elapsed(since: $0, now: now) } ?? ""
            return ("stalled" + since, count, true)
        case .running where head.etaAt != nil:
            return (timeLabel(head.etaAt!, now: now, calendar: calendar), count, false)
        case .running where head.uncounted:
            return (trailing(head, now: now, calendar: calendar).top, count, false)
        case .running, .measuring:
            return ("measuring", count, false)
        case .unknown:
            return ("—", count, false)
        case .done:
            return ("done", "\(jobs.count)/\(jobs.count)", false)
        }
    }

    /// One job's right edge.
    static func trailing(_ job: JobSnapshot, now: Date, calendar: Calendar = .current)
        -> (top: String, bottom: String?, isAlert: Bool) {
        if job.uncounted, job.state == .running {
            return (job.startedAt.map { ActivityClock.elapsed(since: $0, now: now) } ?? "running", nil, false)
        }
        switch job.state {
        case .running:
            return (job.etaAt.map { timeLabel($0, now: now, calendar: calendar) } ?? "measuring", percent(job), false)
        case .measuring:
            return ("measuring", percent(job), false)
        case .stalled:
            return ("stalled", job.stalledSince.map { ActivityClock.elapsed(since: $0, now: now) }, true)
        case .unknown:
            return ("—", nil, false)
        case .done:
            return ("done", nil, false)
        }
    }

    /// The hover text: one line per job.
    static func help(_ jobs: [JobSnapshot], now: Date) -> String {
        jobs.map { help($0, now: now) }.joined(separator: "\n")
    }

    static func help(_ job: JobSnapshot, now: Date) -> String {
        if let note = job.note { return "\(job.label) · \(note)" }
        if job.uncounted {
            let since = job.startedAt.map { " · 経過 \(ActivityClock.elapsed(since: $0, now: now))" } ?? ""
            return job.state == .done ? "\(job.label) · 完了" : "\(job.label)\(since)"
        }
        // No reading yet: 0/0 would read as a count.
        let count = job.total > 0 ? "\(job.label) \(job.done)/\(job.total)" : job.label
        switch job.state {
        case .running:
            guard let eta = job.etaAt else { return count }
            let minutes = max(0, Int((eta.timeIntervalSince(now) / 60).rounded()))
            return "\(count) · あと \(minutes) 分"
        case .measuring: return "\(count) · 計測中"
        case .stalled: return "\(job.label) \(stalledLine(job))"
        case .unknown: return "\(count) · 読めない"
        case .done: return "\(count) · 完了"
        }
    }

    static func stalledLine(_ job: JobSnapshot) -> String {
        "\(job.done)/\(job.total) で止まっている"
    }

    static func fraction(_ job: JobSnapshot) -> Double {
        job.total > 0 ? min(1, Double(job.done) / Double(job.total)) : 0
    }

    /// What one job's bar draws.
    enum Bar: Equatable {
        /// Filled to the fraction over a neutral track.
        case progress(Double)
        /// Filled to the fraction in the error color, over a track of it.
        case stalled(Double)
        /// Full, in the done color.
        case done
        /// No count yet (measuring, or a probe that keeps failing): the track alone.
        case empty
        /// Uncounted and running: stripes, since there is nothing to fill.
        case striped
    }

    static func bar(_ job: JobSnapshot) -> Bar {
        switch job.state {
        case .done: return .done
        case .stalled: return .stalled(fraction(job))
        case .running where job.uncounted: return .striped
        case .running: return .progress(fraction(job))
        case .measuring, .unknown: return job.total > 0 ? .progress(fraction(job)) : .empty
        }
    }

    /// The color the dot is drawn in. A session that is asking or broken keeps its own
    /// color; a stall reads as error; a job running behind an idle session reads as
    /// background, since something is still running.
    static func ringActivity(_ activity: SessionActivity, jobs: [JobSnapshot]) -> SessionActivity {
        guard jobs.contains(where: { $0.state != .done }) else { return activity }
        switch activity {
        case .asking, .error: return activity
        default: break
        }
        if jobs.contains(where: { $0.state == .stalled }) { return .error }
        switch activity {
        case .idle, .unread, .empty: return .background
        default: return activity
        }
    }

    /// A stalled job moves its row into Needs you; nothing else changes the group.
    static func statusGroup(_ activity: SessionActivity, jobs: [JobSnapshot]) -> SidebarStatusGroup {
        jobs.contains { $0.state == .stalled } ? .needsYou : SidebarStatusGroup.of(activity)
    }

    private static func percent(_ job: JobSnapshot) -> String? {
        job.total > 0 ? "\(Int(fraction(job) * 100))%" : nil
    }
}
