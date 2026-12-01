import Foundation
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "CanopySettings")

@Observable
final class CanopySettings {
    nonisolated(unsafe) static let shared = CanopySettings()

    /// False in the daemon, set before `shared` is first touched: it reads the
    /// file the GUI owns and never writes it (`save()` becomes a no-op).
    nonisolated(unsafe) static var persistsChanges = true

    var allowDangerouslySkipPermissions: Bool = false {
        didSet {
            // Toggling the opt-in off must also clamp the recents default
            // away from `.bypassPermissions`; otherwise sidebar reopens
            // would keep launching with bypass while the launcher Picker
            // hides that mode (UI / behavior would diverge).
            if !allowDangerouslySkipPermissions, defaultPermissionMode == .bypassPermissions {
                defaultPermissionMode = .acceptEdits
            }
            save()
        }
    }
    var useCtrlEnterToSend: Bool = false {
        didSet { save() }
    }
    var respectGitIgnore: Bool = true {
        didSet { save() }
    }
    /// Keep each open pane's prompt cache warm while the user is away
    /// (see `KeepAliveCoordinator`).
    ///
    /// Defaults on, unlike a typical "spends money" toggle, because it
    /// spends money only to avoid spending more: a refresh costs a small
    /// fraction of the cache write it prevents (see `KeepAliveCoordinator`
    /// for the ratio, why it depends on the model, and the one refresh it
    /// does not describe), so any session the user returns to is cheaper
    /// with this on. The toggle exists for the case
    /// the arithmetic cannot cover — sessions parked and never resumed,
    /// where every refresh is pure loss.
    var keepAliveEnabled: Bool = true {
        didSet { save() }
    }

    /// Copy the repo's gitignored build artifacts into a newly created
    /// worktree (see `GitWorktree.seedIgnoredFiles`).
    ///
    /// Default on, because without it a fresh worktree usually cannot build at
    /// all, and the copy is APFS copy-on-write — measured at 2.88 s and 95 MB
    /// of real disk for a 132 GB / 100k-file tree. The toggle exists for a
    /// repo whose ignored tree is enormous in FILE COUNT rather than bytes —
    /// the cost is inode creation (~35,000 files/s), so millions of files
    /// is where copy-on-write stops helping.
    var seedWorktreeArtifacts: Bool = true {
        didSet { save() }
    }

    /// Off: a newer Claude Code extension is offered in the launcher instead of installed on its own.
    var autoUpdateExtension: Bool = true {
        didSet { save() }
    }

    /// Hold an idle-sleep assertion while a session is working (`SleepGuard`).
    var preventSleepWhileWorking: Bool = true {
        didSet { save() }
    }

    /// Keep the Mac awake with no busy session too, lid closed included, so a message from
    /// the phone or another Mac always arrives (`SleepGuardPolicy.decide`). Daemon only.
    var stayReachableRemotely: Bool = true {
        didSet { save() }
    }

    /// On battery below this, the Mac is allowed to sleep whatever is running.
    var sleepBatteryFloorPercent: Int = SleepGuardPolicy.defaultBatteryFloorPercent {
        didSet { save() }
    }

    /// Minutes an idle session with no window on it keeps running before the daemon
    /// stops it (`DaemonReaper`); 0 means never. Its row stays in Open either way.
    var sessionIdleLimitMinutes: Int = CanopySettings.defaultSessionIdleLimitMinutes {
        didSet { save() }
    }
    static let defaultSessionIdleLimitMinutes = 240
    /// What Settings offers; a hand-edited value outside it still works.
    static let sessionIdleLimitChoices = [15, 60, 240, 720, 0]

    static func idleLimitLabel(_ minutes: Int) -> String {
        if minutes <= 0 { return "Never" }
        if minutes % 60 == 0 { return minutes == 60 ? "1 hour" : "\(minutes / 60) hours" }
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    /// nil when sessions are never stopped.
    var sessionIdleLimit: TimeInterval? {
        sessionIdleLimitMinutes > 0 ? TimeInterval(sessionIdleLimitMinutes) * 60 : nil
    }
    /// Which pad this Canopy drives: none, the local USB one, or a bridge on
    /// another Mac. Replaces the old `macroPadEnabled` boolean, which is read
    /// once at load for migration and then never written again.
    ///
    /// Only one is ever live. Switching away releases the port, and the
    /// firmware blanks itself on host disconnect, so the pad left behind goes
    /// dark with no code and no user action.
    var macroPadSource: MacroPadSource = .local {
        didSet { save() }
    }

    /// Address of the remote bridge, as the user typed it (`mbp`, `mbp:8765`).
    /// Kept separate from `macroPadSource` so the menu can switch to remote
    /// and back without the address having to be re-entered.
    ///
    /// Stored raw rather than as a parsed endpoint because this is also what
    /// the Settings field shows; it is validated on commit there, and
    /// re-validated at load in case the JSON was edited by hand.
    var macroPadRemoteHost: String = "" {
        didSet { save() }
    }
    /// Whether the pad is mounted rotated 180°, so the key that used to be
    /// first is now last. Reverses BOTH data-flow directions at once — the
    /// LED a pane lights and the pane a key focuses — because both ask
    /// `MacroPadController.paneIndex(forKey:keyCount:reversed:)` the same
    /// key→pane question (the LED loop is written that way round too), and a
    /// pad whose lights and keys disagreed would be worse than either
    /// orientation.
    ///
    /// The reversal is over the pad's whole key count, not over the pane
    /// count: pane *p* stays on key `keyCount - 1 - p` however many panes are
    /// open, instead of the whole block sliding as panes open and close.
    var macroPadReversed: Bool = false {
        didSet { save() }
    }
    /// Dark pad while this Mac's screens are dark (`DisplayDarkMonitor`).
    /// Local pads only.
    var macroPadSleepWithDisplay: Bool = true {
        didSet { save() }
    }
    /// Global LED brightness 0–100. The firmware multiplies this into every
    /// channel, so colors are sent full-scale and this is the only dimming
    /// knob — pre-dimming a color would dim it twice.
    ///
    /// 60 rather than something dimmer because the darkest colour on the pad
    /// has to survive the multiply — see `SessionActivity.ledColor`, which
    /// owns that arithmetic. Two things follow that are easy to miss: idle's
    /// white balance was measured *at this brightness*, so a large change here
    /// re-opens it; and the firmware has its own reason for the same number
    /// (a deep pulse runs out of distinct levels near its floor below it).
    var macroPadBrightness: Int = 60 {
        didSet {
            let clamped = min(100, max(0, macroPadBrightness))
            if clamped != macroPadBrightness {
                macroPadBrightness = clamped
                return // the re-entrant didSet saves
            }
            save()
        }
    }
    /// Default permission mode used when the sidebar reopens a recent
    /// session (closed local row or closed cloud / teleport row). The
    /// Launcher view tracks its own per-session selection separately —
    /// this preference only governs sessions resumed via a single click.
    var defaultPermissionMode: PermissionMode = .acceptEdits {
        didSet { save() }
    }

    /// Shown in the phone's roster and, later, in notification text. Empty
    /// means "use the Mac's own name" — see `MachineIdentity`.
    var machineDisplayName: String = "" {
        didSet { save() }
    }

    /// Off by default. Publishing dials out to a third-party endpoint, so it
    /// is opt-in the way `allowDangerouslySkipPermissions` is.
    var rosterEnabled: Bool = false {
        didSet { save() }
    }

    /// The relay's base URL, e.g. `https://canopy-mobile-relay.example.workers.dev`.
    var rosterEndpoint: String = "" {
        didSet { save() }
    }

    /// Off by default: on, this Mac accepts password-checked attaches on its Tailscale address.
    var mirrorEnabled: Bool = false {
        didSet { save() }
    }

    var mirrorPort: Int = 8770 {
        didSet { save() }
    }

    /// Other Macs this one can attach to: machine id → `host:port`. The
    /// password for each lives in the Keychain (`MirrorAccess.peerToken`).
    var mirrorPeers: [String: String] = [:] {
        didSet { save() }
    }

    let filePath: URL

    /// Suppresses `save()` while `load()` is assigning. Every property's
    /// `didSet` calls `save()`, and `save()` writes EVERY key from memory —
    /// so before this, loading `canopy.macroPadReversed` (line 1 of many)
    /// wrote the not-yet-loaded default of `canopy.defaultPermissionMode` to
    /// disk, and only the later assignment's own `save()` repaired it. The
    /// repair was by adjacency, not by construction: a write failure or a
    /// future early return between the two would have left the user's
    /// permission mode replaced by the default. `load()` now writes once, at
    /// the end, which also keeps the legacy-key retirement in `save()` firing
    /// on the first launch after a migration rather than on the next edit.
    private var isLoading = false

    convenience init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.init(filePath: appSupport.appendingPathComponent("Canopy").appendingPathComponent("settings.json"))
    }

    /// Internal so the probe can point one at a scratch file.
    init(filePath: URL) {
        self.filePath = filePath
        load()
    }

    /// Re-read the keys a daemon acts on, after the GUI changed the file.
    /// Assigns only what changed, so observers (the roster publisher) wake
    /// only for a real change, and never writes.
    func reload(from dict: [String: Any]) {
        isLoading = true
        defer { isLoading = false }
        func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<CanopySettings, T>, _ value: T?) {
            if let value, self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
        }
        set(\.allowDangerouslySkipPermissions, dict["claudeCode.allowDangerouslySkipPermissions"] as? Bool)
        set(\.respectGitIgnore, dict["claudeCode.respectGitIgnore"] as? Bool)
        set(\.keepAliveEnabled, dict["canopy.keepAliveEnabled"] as? Bool)
        set(\.seedWorktreeArtifacts, dict["canopy.seedWorktreeArtifacts"] as? Bool)
        set(\.autoUpdateExtension, dict["canopy.autoUpdateExtension"] as? Bool)
        set(\.preventSleepWhileWorking, dict["canopy.preventSleepWhileWorking"] as? Bool)
        set(\.stayReachableRemotely, dict["canopy.stayReachableRemotely"] as? Bool)
        set(\.sleepBatteryFloorPercent, Self.batteryFloor(dict["canopy.sleepBatteryFloorPercent"]))
        set(\.sessionIdleLimitMinutes, Self.idleLimit(dict["canopy.sessionIdleLimitMinutes"]))
        set(\.defaultPermissionMode, (dict["canopy.defaultPermissionMode"] as? String).flatMap(PermissionMode.init(rawValue:)))
        set(\.machineDisplayName, dict["canopy.machineDisplayName"] as? String)
        set(\.rosterEnabled, dict["canopy.rosterEnabled"] as? Bool)
        set(\.rosterEndpoint, dict["canopy.rosterEndpoint"] as? String)
        // Same clamp as `load()`, for a hand edit that pairs bypass with the opt-in off.
        if !allowDangerouslySkipPermissions, defaultPermissionMode == .bypassPermissions {
            defaultPermissionMode = .acceptEdits
        }
    }

    private func load() {
        isLoading = true
        // `defer` and not a plain assignment at the end: the guard below
        // returns early on a missing or unparseable file.
        defer { isLoading = false }
        guard let data = try? Data(contentsOf: filePath),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            if FileManager.default.fileExists(atPath: filePath.path) {
                logger.error("Settings file \(self.filePath.path, privacy: .public) is unreadable or does not parse; using defaults, and changes will not be saved")
            } else {
                logger.info("No settings file found, using defaults")
            }
            return
        }

        if let allow = dict["claudeCode.allowDangerouslySkipPermissions"] as? Bool {
            allowDangerouslySkipPermissions = allow
        }
        if let ctrl = dict["claudeCode.useCtrlEnterToSend"] as? Bool {
            useCtrlEnterToSend = ctrl
        }
        if let git = dict["claudeCode.respectGitIgnore"] as? Bool {
            respectGitIgnore = git
        }
        if let keepAlive = dict["canopy.keepAliveEnabled"] as? Bool {
            keepAliveEnabled = keepAlive
        }
        if let autoUpdate = dict["canopy.autoUpdateExtension"] as? Bool {
            autoUpdateExtension = autoUpdate
        }
        if let seed = dict["canopy.seedWorktreeArtifacts"] as? Bool {
            seedWorktreeArtifacts = seed
        }
        if let preventSleep = dict["canopy.preventSleepWhileWorking"] as? Bool {
            preventSleepWhileWorking = preventSleep
        }
        if let reachable = dict["canopy.stayReachableRemotely"] as? Bool {
            stayReachableRemotely = reachable
        }
        if let floor = Self.batteryFloor(dict["canopy.sleepBatteryFloorPercent"]) {
            sleepBatteryFloorPercent = floor
        }
        if let limit = Self.idleLimit(dict["canopy.sessionIdleLimitMinutes"]) {
            sessionIdleLimitMinutes = limit
        }
        let storedSourceRaw = dict["canopy.macroPadSource"] as? String
        macroPadRemoteHost = (dict["canopy.macroPadRemoteHost"] as? String) ?? ""
        macroPadSource = MacroPadSource.migrated(
            storedRaw: storedSourceRaw,
            storedHost: macroPadRemoteHost,
            legacyEnabled: dict["canopy.macroPadEnabled"] as? Bool
        )
        // `resolve` degrades a `remote` selector with an unusable stored
        // host to `.off` silently — by design, since `resolve` is pure and
        // probe-reached. This is the one place that can say something about
        // it: settings.json is hand-editable (see the doc comment on
        // `macroPadRemoteHost`), and without this a hand edit that broke the
        // address would leave MacroPad silently off next launch with no
        // trail explaining why.
        if storedSourceRaw == "remote", macroPadSource.isOff {
            logger.notice("MacroPad: stored source was \"remote\" but canopy.macroPadRemoteHost could not be parsed; falling back to Off")
        }
        if let reversed = dict["canopy.macroPadReversed"] as? Bool {
            macroPadReversed = reversed
        } else if dict["canopy.macroPadReversed"] != nil {
            // Same reasoning as the `remote` fallback above: settings.json is
            // hand-editable, and the next save overwrites the bad value with
            // the default, so without this the edit vanishes with no trail.
            logger.notice("MacroPad: canopy.macroPadReversed is not a boolean; ignoring it and keeping \(self.macroPadReversed, privacy: .public)")
        }
        if let sleepWithDisplay = dict["canopy.macroPadSleepWithDisplay"] as? Bool {
            macroPadSleepWithDisplay = sleepWithDisplay
        } else if dict["canopy.macroPadSleepWithDisplay"] != nil {
            logger.notice("MacroPad: canopy.macroPadSleepWithDisplay is not a boolean; ignoring it and keeping \(self.macroPadSleepWithDisplay, privacy: .public)")
        }
        if let brightness = dict["canopy.macroPadBrightness"] as? Int { macroPadBrightness = min(100, max(0, brightness)) }
        if let raw = dict["canopy.defaultPermissionMode"] as? String,
           let mode = PermissionMode(rawValue: raw)
        {
            defaultPermissionMode = mode
        } else if let legacy = UserDefaults.standard.string(forKey: "launcher.permissionMode"),
                  let migrated = PermissionMode(rawValue: legacy)
        {
            // First run after the preference moved into settings.json — seed
            // it from the launcher's last picker value so existing users
            // don't get a surprise "acceptEdits" default for recents.
            defaultPermissionMode = migrated
        }
        if let name = dict["canopy.machineDisplayName"] as? String {
            machineDisplayName = name
        }
        if let rosterOn = dict["canopy.rosterEnabled"] as? Bool {
            rosterEnabled = rosterOn
        }
        if let endpoint = dict["canopy.rosterEndpoint"] as? String {
            rosterEndpoint = endpoint
        }
        if let mirrorOn = dict["canopy.mirrorEnabled"] as? Bool {
            mirrorEnabled = mirrorOn
        }
        if let port = dict["canopy.mirrorPort"] as? Int, (1...65535).contains(port) {
            mirrorPort = port
        }
        if let peers = dict["canopy.mirrorPeers"] as? [String: String] { mirrorPeers = peers }
        // Re-clamp on load: if a stale settings.json paired bypass with a
        // disabled opt-in (manual edit, downgrade, etc.) the launcher
        // Picker would silently drop bypass while the recents default
        // kept it. Force them back into sync.
        if !allowDangerouslySkipPermissions, defaultPermissionMode == .bypassPermissions {
            defaultPermissionMode = .acceptEdits
        }
        logger.info("Loaded settings: allowBypass=\(self.allowDangerouslySkipPermissions, privacy: .public)")
        // One write for the whole load, after every value is in place, so any
        // migration or clamp above reaches disk without the intermediate
        // states doing so first.
        isLoading = false
        save()
    }

    /// A hand-edited value outside the slider's range is clamped into it.
    private static func batteryFloor(_ raw: Any?) -> Int? {
        (raw as? Int).map { min(max($0, SleepGuardPolicy.batteryFloorRange.lowerBound), SleepGuardPolicy.batteryFloorRange.upperBound) }
    }

    /// 30 days.
    static let maxSessionIdleLimitMinutes = 30 * 24 * 60

    /// A hand edit is clamped to 0 (never) through the maximum, so the seconds cannot overflow.
    private static func idleLimit(_ raw: Any?) -> Int? {
        (raw as? Int).map { min(max($0, 0), maxSessionIdleLimitMinutes) }
    }

    private func save() {
        guard !isLoading, Self.persistsChanges, var dict = loadCurrentDict() else { return }
        dict["claudeCode.allowDangerouslySkipPermissions"] = allowDangerouslySkipPermissions
        dict["claudeCode.useCtrlEnterToSend"] = useCtrlEnterToSend
        dict["claudeCode.respectGitIgnore"] = respectGitIgnore
        dict["canopy.keepAliveEnabled"] = keepAliveEnabled
        dict["canopy.seedWorktreeArtifacts"] = seedWorktreeArtifacts
        dict["canopy.autoUpdateExtension"] = autoUpdateExtension
        dict["canopy.preventSleepWhileWorking"] = preventSleepWhileWorking
        dict["canopy.stayReachableRemotely"] = stayReachableRemotely
        dict["canopy.sleepBatteryFloorPercent"] = sleepBatteryFloorPercent
        dict["canopy.sessionIdleLimitMinutes"] = sessionIdleLimitMinutes
        dict["canopy.macroPadSource"] = macroPadSource.rawValue
        dict["canopy.macroPadRemoteHost"] = macroPadRemoteHost
        // Retire the pre-source key on the first save after migration.
        // Assigning nil removes it, so a downgrade sees a fresh install
        // rather than a stale boolean fighting the selector.
        dict["canopy.macroPadEnabled"] = nil
        dict["canopy.macroPadReversed"] = macroPadReversed
        dict["canopy.macroPadSleepWithDisplay"] = macroPadSleepWithDisplay
        dict["canopy.macroPadBrightness"] = macroPadBrightness
        dict["canopy.defaultPermissionMode"] = defaultPermissionMode.rawValue
        dict["canopy.machineDisplayName"] = machineDisplayName
        dict["canopy.rosterEnabled"] = rosterEnabled
        dict["canopy.rosterEndpoint"] = rosterEndpoint
        dict["canopy.mirrorEnabled"] = mirrorEnabled
        dict["canopy.mirrorPort"] = mirrorPort
        // Retired: the daemon listens on `mirrorPort` now.
        dict["canopy.daemonPort"] = nil
        dict["canopy.mirrorPeers"] = mirrorPeers
        writeDict(dict)
    }

    /// Remove any SSH wrapper path written by pre-env-var Canopy builds.
    /// Preserves wrappers set by the user or other tools (e.g. custom tracing
    /// wrappers) by only clearing values that point at our bundled script.
    func clearStaleSSHWrapper() {
        // The daemon never writes this file; leave the scrub to the GUI.
        guard Self.persistsChanges, var dict = loadCurrentDict() else { return }
        guard let current = dict["claudeCode.claudeProcessWrapper"] as? String,
              (current as NSString).lastPathComponent == "ssh-claude-wrapper.sh"
        else { return }
        dict.removeValue(forKey: "claudeCode.claudeProcessWrapper")
        writeDict(dict)
        logger.info("Cleared stale SSH wrapper from settings: \(current, privacy: .public)")
    }

    /// The file as it is now, for a read-modify-write. `[:]` when there is no
    /// file; nil when one exists but cannot be read or parsed, so a save does not replace
    /// every setting in it with only the keys this process knows. The vscode
    /// shim writes keys here too (`workspace.js` `update`).
    private func loadCurrentDict() -> [String: Any]? {
        let data: Data
        do {
            data = try Data(contentsOf: filePath)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            logger.error("Settings file \(self.filePath.path, privacy: .public) unreadable; not saving over it: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        do {
            guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logger.error("Settings file \(self.filePath.path, privacy: .public) is not a JSON object; not saving over it")
                return nil
            }
            return dict
        } catch {
            logger.error("Settings file \(self.filePath.path, privacy: .public) does not parse; not saving over it: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func writeDict(_ dict: [String: Any]) {
        guard Self.persistsChanges else { return }
        do {
            let dir = filePath.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            // Atomic: the vscode shim reads this file while the GUI writes it.
            try data.write(to: filePath, options: .atomic)
        } catch {
            logger.error("Failed to save settings: \(error.localizedDescription, privacy: .public)")
        }
    }
}
