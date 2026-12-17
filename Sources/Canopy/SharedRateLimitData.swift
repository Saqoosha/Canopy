import Foundation
import Observation
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "RateLimit")

/// Rate-limit data for every account the open sessions use.
///
/// Rate limits are per Anthropic account, not per session. One record used to
/// serve every session, on the assumption that they all shared this Mac's
/// account — an SSH remote session logged in elsewhere then wrote the remote
/// account's numbers into the same record, and the sidebar flipped between the
/// two (issue #214). Now each `ShimProcess` writes into the record for ITS
/// account: `local` for a local session or a remote host signed in as the
/// same account, a separate record otherwise.
@MainActor
@Observable
final class SharedRateLimitData {
    static let shared = SharedRateLimitData()

    /// This Mac's account. Readers that predate #214 — the roster, and the
    /// keep-alive ceiling for a local session — read this one.
    let local = RateLimitAccount(label: nil)

    /// Every other account an open session is signed in as, in first-seen
    /// order, keyed by the identity `RateLimitAccount.Key` describes.
    private(set) var others: [RateLimitAccount] = []

    private init() {}

    /// The record a session writes into. `nil` means "this Mac's account" or
    /// a remote host that turned out to be signed in as the same account. A
    /// host key whose account has since been learned resolves to that
    /// account's record (see `noteResolved`).
    func account(for key: RateLimitAccount.Key?) -> RateLimitAccount {
        let key = canonicalKey(for: key)
        guard let key else { return local }
        if let existing = others.first(where: { $0.key == key }) { return existing }
        let account = RateLimitAccount(label: key.label, key: key)
        others.append(account)
        return account
    }

    /// What a host turned out to be signed in as, once any session's SSH
    /// read succeeded. Written by `ShimProcess` when it resolves; a session
    /// whose own read failed and fell back to `.host` then writes into the
    /// learned account's record from its next write, because shims look
    /// their record up by key rather than holding it. A `.host` key records
    /// nothing — that would only say "still unknown".
    func noteResolved(host: String, key: RateLimitAccount.Key?) {
        if case .host = key { return }
        hostAccounts[RateLimitAccount.Key.normalizedHost(host)] = key
    }

    /// The key a record is filed under, with a learned host folded in. Pure,
    /// unlike `account(for:)`, which appends on a miss — so this is what a
    /// view body may ask.
    func canonicalKey(for key: RateLimitAccount.Key?) -> RateLimitAccount.Key? {
        if case .host(let host) = key, let learned = hostAccounts[host] { return learned }
        return key
    }

    private var hostAccounts: [String: RateLimitAccount.Key?] = [:]

    /// The record for a key if one exists. Pure, like `canonicalKey`: asking
    /// about an account nobody has fetched must not create a record for it.
    func existing(for key: RateLimitAccount.Key?) -> RateLimitAccount? {
        let key = canonicalKey(for: key)
        guard let key else { return local }
        return others.first { $0.key == key }
    }

    // MARK: - Formatting

    /// Format reset Date as relative string: "18m", "2h05m", "4d", "soon"
    static nonisolated func formatResetTime(_ date: Date?) -> String {
        guard let date else { return "" }
        let seconds = Int(date.timeIntervalSinceNow)
        guard seconds > 0 else { return "soon" }

        let minutes = seconds / 60
        if minutes == 0 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainMinutes = minutes % 60
        if hours < 24 {
            return remainMinutes > 0 ? "\(hours)h\(String(format: "%02d", remainMinutes))m" : "\(hours)h"
        }
        return "\(hours / 24)d"
    }

    /// Format reset Date as absolute date+time, e.g. "Today at 6:09 PM" or "May 20 at 12:00 AM".
    /// MainActor-isolated (inherits from class) — DateFormatter is reused per call by SwiftUI body redraws.
    static func formatAbsoluteResetTime(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// One account's rate limits: the 5-hour and weekly windows plus the
/// per-model buckets, written by every session signed in as that account.
@MainActor
@Observable
final class RateLimitAccount {
    /// How a remote session's account is identified. By email when the
    /// remote host's `~/.claude.json` could be read; by host when it could
    /// not, so an unreadable host still gets its own record rather than
    /// polluting this Mac's.
    enum Key: Hashable, Sendable {
        case email(String)
        case host(String)

        var label: String {
            switch self {
            case .email(let email): return email
            case .host(let host): return host
            }
        }

        /// `user@Host` with only the host part lowercased: host names are
        /// case-insensitive, SSH user names are not, and `Alice@server` and
        /// `alice@server` are two logins that must not share a record.
        static func normalizedHost(_ host: String) -> String {
            guard let at = host.lastIndex(of: "@") else { return host.lowercased() }
            return host[...at] + host[host.index(after: at)...].lowercased()
        }
    }

    /// What the sidebar heads this account's block with. `nil` for the local
    /// account, whose email comes from `ClaudeAccountInfo` at render time.
    let label: String?
    let key: Key?

    init(label: String?, key: Key? = nil) {
        self.label = label
        self.key = key
    }

    // 5hr session rate limit
    var sessionPct: Int = 0
    var sessionResetDate: Date?
    /// The server said this account has no 5-hour window (`five_hour: null`
    /// beside `seven_day`, verified Ultra). A nil `sessionResetDate` alone
    /// does not mean that: a window that has not started has no reset either.
    var hasNoSessionWindow = false

    // 7-day all-models rate limit
    var weeklyPct: Int = 0
    var weeklyResetDate: Date?

    // 7-day Sonnet-only rate limit
    var weeklyPctSonnet: Int = 0
    var weeklyResetDateSonnet: Date?

    /// Per-model weekly buckets from the raw usage payload's `model_scoped`
    /// array (e.g. "Weekly Fable").
    ///
    /// Staleness caveat: ONLY the raw CLI `get_usage` path
    /// (`updateFromRawUsage`) writes this — the extension's usage_update
    /// transform drops the field, so `update(from:)` deliberately leaves
    /// it untouched. If the raw path ever stops responding, the 5hr/weekly
    /// bars keep updating while these rows silently freeze at their last
    /// value; watch `log show --predicate 'subsystem == "sh.saqoo.Canopy"
    /// AND category == "RateLimit"'` for `extractRawUsage`'s shape-mismatch
    /// warning in ShimProcess — that is the discovery signal for that
    /// failure. Persistent well-formed omission of the `model_scoped` key
    /// alone is detected separately (see `updateFromRawUsage`'s absence
    /// counter). Also: raw responses that arrive WITHOUT the `model_scoped`
    /// key deliberately keep the last value (see the semantics block in
    /// `updateFromRawUsage`); stale rows are hidden at render time by
    /// `SidebarAccountSection`'s resetDate filter once their reset time
    /// passes.
    struct ModelScopedLimit: Equatable, Identifiable {
        let displayName: String
        let pct: Int
        let resetDate: Date?

        /// SidebarAccountSection's ForEach identity. The server owns the
        /// names, so `updateFromRawUsage` also dedupes on this.
        var id: String { displayName }

        /// Validating construction from one raw `model_scoped` entry —
        /// keeps the parse rules (non-empty name, clamped pct, ISO8601
        /// reset) inside the type instead of at the call site.
        init?(json: [String: Any]) {
            guard let name = json["display_name"] as? String, !name.isEmpty else { return nil }
            // Match applyRawWindow's "malformed → keep previous" promise:
            // a stateless value type can't carry "previous", so instead of
            // silently synthesizing 0% (indistinguishable from a real
            // no-usage row) we drop the entry and log. The row disappears
            // for one tick; the next well-formed payload rebuilds it.
            guard let parsedPct = RateLimitAccount.parseUtilizationStrict(json["utilization"]) else {
                logger.warning("model_scoped entry '\(name, privacy: .public)': unparseable utilization (\(String(describing: json["utilization"]), privacy: .public)); dropping row")
                return nil
            }
            displayName = name
            pct = parsedPct
            if let iso = json["resets_at"] as? String {
                if let parsedDate = RateLimitAccount.parseISO8601(iso) {
                    resetDate = parsedDate
                } else {
                    logger.warning("model_scoped entry '\(name, privacy: .public)': unparseable resets_at '\(iso, privacy: .public)'; treating as nil")
                    resetDate = nil
                }
            } else {
                resetDate = nil
            }
        }

        /// SidebarAccountSection's render-time filter. Hides rows whose
        /// weekly window has already elapsed — the "keep previous on
        /// absent" branch in `updateFromRawUsage` intentionally leaves
        /// dropped-by-server buckets in place, and this is the mechanism
        /// that lets them fall off once their reset date passes.
        var isFresh: Bool {
            guard let resetDate else { return true }
            return resetDate > Date()
        }
    }

    var modelScoped: [ModelScopedLimit] = []

    /// Counter for consecutive `updateFromRawUsage` ticks in which the
    /// payload was well-formed but simply lacked the `model_scoped` key.
    /// Warns once when the streak crosses the threshold so a persistent
    /// server-side drop (as opposed to the intermittent transient the
    /// "absent → keep previous" branch is tuned for) is discoverable.
    /// Reset by any tick where model_scoped is present in any form.
    private var consecutiveModelScopedAbsences: Int = 0
    private static let modelScopedAbsenceWarnThreshold = 10

    // Throttle: only one session on this account needs to request usage updates
    private var lastUsageUpdateTime: Date = .distantPast
    private static let updateInterval: TimeInterval = 60

    /// When usage numbers last reached this account from any writer (shim, mirror frame, direct fetch).
    private var lastAppliedTime: Date = .distantPast

    /// When numbers last arrived; nil before the first.
    var lastAppliedAt: Date? { lastAppliedTime == .distantPast ? nil : lastAppliedTime }

    /// One `get_usage` row. Dates are epoch seconds; a key is absent when unknown. Before the first
    /// numbers arrive the row has no percentages; a window whose reset has passed reads 0%.
    func usageWire(email: String?, now: Date) -> [String: Any] {
        var row: [String: Any] = ["local": key == nil]
        if let name = label ?? email { row["account"] = name }
        guard let updated = lastAppliedAt else { return row }
        row["updatedAt"] = Int(updated.timeIntervalSince1970)
        row["hasSessionWindow"] = !hasNoSessionWindow
        func window(_ pct: Int, _ reset: Date?, _ pctKey: String, _ resetKey: String) {
            if let reset, reset <= now { row[pctKey] = 0; return }
            row[pctKey] = pct
            if let reset { row[resetKey] = Int(reset.timeIntervalSince1970) }
        }
        if !hasNoSessionWindow { window(sessionPct, sessionResetDate, "sessionPct", "sessionResetsAt") }
        window(weeklyPct, weeklyResetDate, "weeklyPct", "weeklyResetsAt")
        if weeklyResetDateSonnet != nil || weeklyPctSonnet > 0 {
            window(weeklyPctSonnet, weeklyResetDateSonnet, "weeklySonnetPct", "weeklySonnetResetsAt")
        }
        let scoped = modelScoped.filter { ($0.resetDate ?? .distantFuture) > now }.map { limit -> [String: Any] in
            var entry: [String: Any] = ["name": limit.displayName, "pct": limit.pct]
            if let date = limit.resetDate { entry["resetsAt"] = Int(date.timeIntervalSince1970) }
            return entry
        }
        if !scoped.isEmpty { row["modelScoped"] = scoped }
        return row
    }

    /// Whether numbers arrived within `interval`. Unlike `requestedWithin`, a request that failed does not count.
    func appliedWithin(_ interval: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastAppliedTime) < interval
    }

    /// Whether a request went out within `interval`, without starting the throttle.
    func requestedWithin(_ interval: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastUsageUpdateTime) < interval
    }

    /// Returns true if enough time has passed since the last update request.
    /// Call this before sending request_usage_update — only the first session to call wins.
    func shouldRequestUpdate() -> Bool {
        guard Date().timeIntervalSince(lastUsageUpdateTime) >= Self.updateInterval else { return false }
        noteUsageRequested()
        return true
    }

    /// Start the throttle interval now. For a writer that already has the
    /// numbers in hand (`ClaudeUsageDirect`), so it never blocks a shim's
    /// request on a fetch that failed.
    func noteUsageRequested() {
        lastUsageUpdateTime = Date()
    }

    func update(from utilization: [String: Any]) {
        lastAppliedTime = Date()
        if let entry = utilization["fiveHour"] as? [String: Any] {
            hasNoSessionWindow = false
            sessionPct = entry["utilization"].map { Self.parseUtilization($0) } ?? 0
            sessionResetDate = (entry["resetsAt"] as? String).flatMap { Self.parseISO8601($0) }
        }
        if let entry = utilization["sevenDay"] as? [String: Any] {
            weeklyPct = entry["utilization"].map { Self.parseUtilization($0) } ?? 0
            weeklyResetDate = (entry["resetsAt"] as? String).flatMap { Self.parseISO8601($0) }
        }
        if let sevenDaySonnet = utilization["sevenDaySonnet"] as? [String: Any] {
            weeklyPctSonnet = sevenDaySonnet["utilization"].map { Self.parseUtilization($0) } ?? 0
            weeklyResetDateSonnet = (sevenDaySonnet["resetsAt"] as? String).flatMap { Self.parseISO8601($0) }
        } else {
            weeklyPctSonnet = 0
            weeklyResetDateSonnet = nil
        }
    }

    /// Update from the RAW `/api/oauth/usage` shape (snake_case), delivered
    /// via the CLI's `get_usage` response. Unlike `update(from:)` (the
    /// extension's camelCase usage_update) this includes `model_scoped`.
    /// Shape: { five_hour: {utilization, resets_at}, seven_day: {...},
    ///          seven_day_sonnet: {...}, model_scoped: [{display_name,
    ///          utilization, resets_at}, ...] }
    ///
    /// Two writers race into the same fields every ~60 s (this raw path +
    /// the extension's transform), so a present-but-unparseable field
    /// keeps the previous value instead of degrading to 0/nil — one
    /// malformed raw payload must not zero a bar or blank the whole
    /// sidebar Usage section (whose visibility keys off the reset dates).
    func updateFromRawUsage(_ rateLimits: [String: Any]) {
        lastAppliedTime = Date()
        // A wrong-type window keeps its last value and warns, so schema drift
        // is findable via the RateLimit log category. `five_hour: null`
        // beside a `seven_day` window is not drift: the account has no
        // 5-hour window (verified Ultra), the shape the extension's own
        // `get_usage` transform also reads as "no window".
        if let entry = rateLimits["five_hour"] as? [String: Any] {
            hasNoSessionWindow = false
            applyRawWindow(entry, label: "five_hour", pct: &sessionPct, reset: &sessionResetDate)
        } else if rateLimits["five_hour"] is NSNull, rateLimits["seven_day"] is [String: Any] {
            hasNoSessionWindow = true
            sessionPct = 0
            sessionResetDate = nil
        } else if let value = rateLimits["five_hour"], !(value is NSNull) {
            logger.warning("raw usage five_hour: unexpected type (\(String(describing: value), privacy: .public)); keeping previous")
        }
        if let entry = rateLimits["seven_day"] as? [String: Any] {
            applyRawWindow(entry, label: "seven_day", pct: &weeklyPct, reset: &weeklyResetDate)
        } else if let value = rateLimits["seven_day"], !(value is NSNull) {
            logger.warning("raw usage seven_day: unexpected type (\(String(describing: value), privacy: .public)); keeping previous")
        }
        // seven_day_sonnet: absent OR explicit null both mean "account no
        // longer has this bucket" — clear so the two update paths (raw +
        // extension transform) don't disagree based on response ordering.
        // A wrong-type payload is a schema drift signal, not a plan change:
        // keep previous and warn instead of masking the drift as a plan
        // downgrade.
        if let entry = rateLimits["seven_day_sonnet"] as? [String: Any] {
            applyRawWindow(entry, label: "seven_day_sonnet", pct: &weeklyPctSonnet, reset: &weeklyResetDateSonnet)
        } else if let value = rateLimits["seven_day_sonnet"], !(value is NSNull) {
            logger.warning("raw usage seven_day_sonnet: unexpected type (\(String(describing: value), privacy: .public)); keeping previous")
        } else {
            weeklyPctSonnet = 0
            weeklyResetDateSonnet = nil
        }
        // model_scoped semantics differ from the 5hr/weekly/sonnet windows.
        // Anthropic's `/api/oauth/usage` has been observed omitting the
        // `model_scoped` key on some responses even when per-model usage
        // is unchanged; the old "absent → wipe" branch made the per-model
        // rows (e.g. Weekly Fable) flicker in and out on every ~60s tick.
        // Treat absent as "unknown, keep previous" rather than "empty" and
        // rely on `SidebarAccountSection`'s render-time resetDate filter to
        // hide stale rows once their reset window elapses.
        //   - present as [[String: Any]] → apply (may clear on [])
        //   - present as NSNull → clear (server says "no per-model data")
        //   - absent → keep previous (bump absence counter; see below)
        //   - present as some other type → keep previous + warn
        if let scoped = rateLimits["model_scoped"] as? [[String: Any]] {
            consecutiveModelScopedAbsences = 0
            let parsed = scoped.compactMap { ModelScopedLimit(json: $0) }
            // If any entry was dropped by `ModelScopedLimit.init?` (each
            // dropped row already logged its own reason), treat the whole
            // array as malformed and keep previous state rather than
            // partially overwriting. Two failure modes this guards against:
            //   1. All entries invalid → `compactMap` returns [] → without
            //      this guard, would clear modelScoped as if the server
            //      had sent an explicit empty array (semantically wrong —
            //      an all-invalid non-empty array is NOT "server says
            //      empty", it's payload corruption).
            //   2. Some valid + some invalid → without this guard, the
            //      previously-fresh state for the invalid rows would be
            //      overwritten with only the valid subset, silently
            //      dropping known-good buckets.
            guard parsed.count == scoped.count else {
                logger.warning("raw usage model_scoped: \(scoped.count - parsed.count, privacy: .public) of \(scoped.count, privacy: .public) entries malformed; keeping previous")
                return
            }
            // Dedupe on displayName (the ForEach identity) — server-owned
            // values carry no uniqueness guarantee, and duplicate IDs are
            // undefined behavior for SwiftUI's ForEach.
            var seen = Set<String>()
            modelScoped = parsed.filter { seen.insert($0.displayName).inserted }
        } else if rateLimits["model_scoped"] is NSNull {
            modelScoped = []
            consecutiveModelScopedAbsences = 0
        } else if rateLimits["model_scoped"] != nil {
            logger.warning("raw usage model_scoped: unexpected type (\(String(describing: rateLimits["model_scoped"]), privacy: .public)); keeping previous")
            consecutiveModelScopedAbsences = 0
        } else {
            // Absent from an otherwise well-formed payload. Anti-flicker
            // branch — but a persistent server-side drop would freeze
            // per-model rows with no discoverable trace. `== threshold`
            // (not `>=`) so the warning fires exactly once per streak.
            consecutiveModelScopedAbsences += 1
            if consecutiveModelScopedAbsences == Self.modelScopedAbsenceWarnThreshold {
                logger.warning("raw usage model_scoped: absent for \(Self.modelScopedAbsenceWarnThreshold, privacy: .public) consecutive updates (~\(Self.modelScopedAbsenceWarnThreshold, privacy: .public)min at 60s throttle); per-model rows may be stale")
            }
        }
    }

    /// Apply one raw rate-limit window in place. Present-but-malformed
    /// fields keep the previous value (with a log); a genuinely absent
    /// `resets_at` clears the date (the window really has no reset).
    private func applyRawWindow(_ entry: [String: Any], label: String, pct: inout Int, reset: inout Date?) {
        if let parsed = Self.parseUtilizationStrict(entry["utilization"]) {
            pct = parsed
        } else {
            logger.warning("raw usage \(label, privacy: .public): unparseable utilization (\(String(describing: entry["utilization"]), privacy: .public)); keeping previous")
        }
        if let iso = entry["resets_at"] as? String {
            if let date = Self.parseISO8601(iso) {
                reset = date
            } else {
                logger.warning("raw usage \(label, privacy: .public): unparseable resets_at '\(iso, privacy: .public)'; keeping previous")
            }
        } else if entry["resets_at"] == nil {
            reset = nil
        } else {
            logger.warning("raw usage \(label, privacy: .public): non-string resets_at; keeping previous")
        }
    }

    /// This record in the raw `rate_limits` shape `updateFromRawUsage` reads,
    /// for a mirror client on another Mac (`MirrorUsagePublisher`). Nil while
    /// neither window has arrived — the sidebar keys its whole block off the
    /// reset dates, so a payload without them would only render zeros.
    /// Utilization goes out as an `Int` percent: a `Double` at or below 1.0 is
    /// read back as a fraction.
    func rawUsagePayload() -> [String: Any]? {
        guard sessionResetDate != nil || weeklyResetDate != nil else { return nil }
        func window(_ pct: Int, _ reset: Date?) -> [String: Any] {
            var entry: [String: Any] = ["utilization": pct]
            if let reset { entry["resets_at"] = Self.isoFormatterStandard.string(from: reset) }
            return entry
        }
        var payload: [String: Any] = [
            "five_hour": hasNoSessionWindow ? NSNull() : window(sessionPct, sessionResetDate),
            "seven_day": window(weeklyPct, weeklyResetDate),
            "model_scoped": modelScoped.map { scoped -> [String: Any] in
                var entry = window(scoped.pct, scoped.resetDate)
                entry["display_name"] = scoped.displayName
                return entry
            },
        ]
        if weeklyResetDateSonnet != nil {
            payload["seven_day_sonnet"] = window(weeklyPctSonnet, weeklyResetDateSonnet)
        }
        return payload
    }

    /// The percent the keep-alive quota ceiling compares: the 5-hour window,
    /// or the weekly one on an account that has no 5-hour window (verified
    /// Ultra), where the 5-hour percent would stay 0 and the ceiling would
    /// never apply. An elapsed reset date reads as an empty window, so a
    /// ceiling hit while nobody is talking to the API can release itself.
    func keepAliveQuotaPct(now: Date) -> Int {
        if hasNoSessionWindow {
            let elapsed = weeklyResetDate.map { $0 <= now } ?? false
            return elapsed ? 0 : weeklyPct
        }
        let elapsed = sessionResetDate.map { $0 <= now } ?? false
        return elapsed ? 0 : sessionPct
    }

    /// Whether a new session on this account would be refused, read off the
    /// last numbers. A window at 100% counts only until its reset time, so
    /// stale numbers cannot keep an account marked out forever. The weekly
    /// window is named first because it is the longer wait.
    func availability(now: Date = Date()) -> AccountAvailability {
        guard sessionResetDate != nil || weeklyResetDate != nil else { return .unknown }
        if weeklyPct >= 100, let reset = weeklyResetDate, reset > now {
            return .exhausted(limitLabel: "weekly", resetsAt: reset)
        }
        if sessionPct >= 100, let reset = sessionResetDate, reset > now {
            return .exhausted(limitLabel: "5-hour", resetsAt: reset)
        }
        return .available
    }

    /// Effective weekly limit: Sonnet-specific when using Sonnet, otherwise all-models.
    func effectiveWeeklyPct(for model: String) -> Int {
        model.lowercased().contains("sonnet") && weeklyResetDateSonnet != nil ? weeklyPctSonnet : weeklyPct
    }

    func effectiveWeeklyResetDate(for model: String) -> Date? {
        model.lowercased().contains("sonnet") && weeklyResetDateSonnet != nil ? weeklyResetDateSonnet : weeklyResetDate
    }

    // MARK: - Parsing helpers

    private nonisolated static func parseUtilization(_ value: Any) -> Int {
        parseUtilizationStrict(value) ?? 0
    }

    /// nil when the value is missing or not numeric — lets raw-payload
    /// callers distinguish "malformed" (keep previous value) from a real 0.
    /// nonisolated: also called from ModelScopedLimit.init?(json:), which
    /// does not inherit the class's MainActor isolation.
    private nonisolated static func parseUtilizationStrict(_ value: Any?) -> Int? {
        if let intVal = value as? Int {
            return min(100, max(0, intVal))
        } else if let doubleVal = value as? Double {
            let pct = doubleVal <= 1.0 ? doubleVal * 100 : doubleVal
            return Int(min(100, max(0, pct)))
        }
        return nil
    }

    // ISO8601DateFormatter is documented thread-safe; nonisolated(unsafe)
    // lets the nonisolated parse helpers (used by ModelScopedLimit's init)
    // share the cached instances.
    private nonisolated(unsafe) static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private nonisolated(unsafe) static let isoFormatterStandard = ISO8601DateFormatter()

    private nonisolated static func parseISO8601(_ isoString: String) -> Date? {
        if let date = isoFormatterWithFractional.date(from: isoString) { return date }
        return isoFormatterStandard.date(from: isoString)
    }
}
