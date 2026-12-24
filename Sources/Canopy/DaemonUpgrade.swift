import Foundation

/// A daemon outlives the app update that replaced its binary: launchd keeps the
/// old process until it exits. The daemon notices the new build on disk and
/// restarts itself (exit non-zero, so launchd's KeepAlive starts the new one)
/// once no session is in the middle of anything.
enum DaemonUpgrade {
    /// The build the running process was launched from, read once.
    static let launchedBuild: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    /// The marketing version (`3.12.0`) beside `launchedBuild`, for display only.
    static let launchedVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    /// The build now on disk, read fresh; `Bundle.main` caches the launch-time Info.plist.
    static func onDiskBuild(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        onDiskBuildAndVersion(bundleURL: bundleURL).build
    }

    /// Build and marketing version from one read, so the two cannot come from different bundles.
    static func onDiskBuildAndVersion(bundleURL: URL = Bundle.main.bundleURL) -> (build: String?, version: String?) {
        let plist = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return (nil, nil) }
        return (dict["CFBundleVersion"] as? String, dict["CFBundleShortVersionString"] as? String)
    }

    /// Restart only for a readable, different build that was already on disk at the previous
    /// check (a non-atomic copy can land Info.plist before the executable), only under launchd
    /// (nothing else would start the new build), and never while a session would lose
    /// something (`ShimProcess.upgradeBlocker`).
    static func shouldRestart(launchedBuild: String?, onDiskBuild: String?, previousOnDiskBuild: String?,
                              underLaunchd: Bool, blocked: Bool) -> Bool {
        guard let launchedBuild, let onDiskBuild, launchedBuild != onDiskBuild,
              previousOnDiskBuild == onDiskBuild else { return false }
        return underLaunchd && !blocked
    }

    /// launchd names a job's process with its label in `XPC_SERVICE_NAME`.
    static func isUnderLaunchd(env: [String: String], bundleId: String) -> Bool {
        env["XPC_SERVICE_NAME"] == DaemonRegistration.label(bundleId: bundleId)
    }

    /// The frame a daemon sends each attached client just before it restarts for an upgrade.
    static let restartingFrameType = "daemon_restarting"

    /// Why `restart_now` must not exit, or nil. Without launchd nothing would start the new build.
    static func restartNowRefusal(pendingBuild: String?, underLaunchd: Bool) -> String? {
        guard pendingBuild != nil else { return "no update is waiting" }
        guard underLaunchd else { return "the session service was not started by launchd, so nothing would start the new build" }
        return nil
    }

    /// The frame type control subscribers receive.
    static let stateFrameType = "upgrade_state"
}

/// macOS refuses the microphone to a process whose binary an app update has moved away, whatever
/// System Settings says: tccd cannot look up its path. The daemon is in that state from an update
/// until its restart, and the extension reports it as "Microphone access is off".
enum MicrophoneAfterUpdate {
    /// Mirrors on other Macs show it too, so it says which Mac's sidebar.
    static let message = "Canopy was updated. The microphone stays off until its session service restarts: "
        + "click “Update ready” in the sidebar on the Mac running this session."

    /// The error the extension (2.1.357) closes a dictation channel with on a refusal.
    static let extensionError = "Microphone access is denied in system settings"

    /// `frame` with a microphone refusal explained by the waiting update, or `frame` unchanged.
    /// `isPending` reads the disk, so it is evaluated only for a frame that carries a refusal.
    static func patching(_ frame: [String: Any], isPending: @autoclosure () -> Bool) -> [String: Any] {
        guard frame["type"] as? String == "from-extension",
              var message = frame["message"] as? [String: Any] else { return frame }
        switch message["type"] as? String {
        case "close_channel":
            guard message["error"] as? String == extensionError, isPending() else { return frame }
            message["error"] = Self.message
        case let kind? where kind == "response" || kind == "request":
            guard var body = message[kind] as? [String: Any],
                  ["init_response", "update_state"].contains(body["type"] as? String ?? ""),
                  var state = body["state"] as? [String: Any],
                  state["speechToTextMicDenied"] as? Bool == true, isPending() else { return frame }
            // The webview shows its own System Settings text while this is true.
            state["speechToTextMicDenied"] = false
            state["speechToTextRefusal"] = Self.message
            body["state"] = state
            message[kind] = body
        default:
            return frame
        }
        var out = frame
        out["message"] = message
        return out
    }

    /// True in a daemon whose build on disk is no longer the one it runs. Only a daemon publishes
    /// `DaemonUpgradeCenter.state`, and it does so once a minute, so the disk is read here.
    @MainActor static var isPending: Bool {
        guard DaemonUpgradeCenter.shared.state != nil, let onDisk = DaemonUpgrade.onDiskBuild() else { return false }
        return onDisk != DaemonUpgrade.launchedBuild
    }
}

/// One session holding a daemon upgrade, and why (`ShimProcess.upgradeBlocker`).
struct UpgradeHold: Equatable {
    let key: String  // OpenSession.id, as `session_state` keys rows
    let title: String
    let reason: String
}

/// A live shim still on an older extension than the one installed.
struct StaleExtensionSession: Equatable {
    let key: String
    let title: String
    let running: String
    /// Why restarting it now would lose something, or nil.
    let blocker: String?
}

struct ExtensionUpgradeState: Equatable {
    let installed: String
    let stale: [StaleExtensionSession]

    /// Sessions whose shim started on a version other than the one installed. A shim whose
    /// version could not be read is left out: listing it would offer a restart that may change nothing.
    static func assemble(installed: String?,
                         sessions: [(key: String, title: String, running: String?, blocker: String?)]) -> ExtensionUpgradeState? {
        guard let installed else { return nil }
        let stale = sessions.compactMap { row -> StaleExtensionSession? in
            guard let running = row.running, running != installed else { return nil }
            return StaleExtensionSession(key: row.key, title: row.title, running: running, blocker: row.blocker)
        }
        return ExtensionUpgradeState(installed: installed, stale: stale)
    }
}

/// What the daemon tells the GUI about updates it has not applied yet.
struct UpgradeState: Equatable {
    var runningBuild: String
    var pendingBuild: String?
    /// Marketing versions for display; absent from a daemon built before these fields existed.
    var runningVersion: String?
    var pendingVersion: String?
    var heldBy: [UpgradeHold]
    var notUnderLaunchd: Bool
    var extensionState: ExtensionUpgradeState?

    var isEmpty: Bool { pendingBuild == nil && (extensionState?.stale.isEmpty ?? true) }

    var wire: [String: Any] {
        var dict: [String: Any] = [
            "runningBuild": runningBuild,
            "heldBy": heldBy.map { ["key": $0.key, "title": $0.title, "reason": $0.reason] },
            "notUnderLaunchd": notUnderLaunchd,
        ]
        if let pendingBuild { dict["pendingBuild"] = pendingBuild }
        if let runningVersion { dict["runningVersion"] = runningVersion }
        if let pendingVersion { dict["pendingVersion"] = pendingVersion }
        if let extensionState {
            let stale = extensionState.stale.map { row -> [String: Any] in
                var r: [String: Any] = ["key": row.key, "title": row.title, "running": row.running]
                if let blocker = row.blocker { r["blocker"] = blocker }
                return r
            }
            dict["extension"] = ["installed": extensionState.installed, "stale": stale] as [String: Any]
        }
        return dict
    }

    init(runningBuild: String, pendingBuild: String?, heldBy: [UpgradeHold], notUnderLaunchd: Bool,
         extensionState: ExtensionUpgradeState?, runningVersion: String? = nil, pendingVersion: String? = nil) {
        self.runningBuild = runningBuild
        self.pendingBuild = pendingBuild
        self.runningVersion = runningVersion
        self.pendingVersion = pendingVersion
        self.heldBy = heldBy
        self.notUnderLaunchd = notUnderLaunchd
        self.extensionState = extensionState
    }

    init?(wire: [String: Any]) {
        guard let running = wire["runningBuild"] as? String,
              let holds = wire["heldBy"] as? [[String: Any]] else { return nil }
        var parsedHolds: [UpgradeHold] = []
        for h in holds {
            guard let key = h["key"] as? String, let title = h["title"] as? String,
                  let reason = h["reason"] as? String else { return nil }
            parsedHolds.append(UpgradeHold(key: key, title: title, reason: reason))
        }
        var ext: ExtensionUpgradeState?
        if let e = wire["extension"] as? [String: Any] {
            guard let installed = e["installed"] as? String, let rows = e["stale"] as? [[String: Any]] else { return nil }
            var stale: [StaleExtensionSession] = []
            for r in rows {
                guard let key = r["key"] as? String, let title = r["title"] as? String,
                      let runningVersion = r["running"] as? String else { return nil }
                stale.append(StaleExtensionSession(key: key, title: title, running: runningVersion,
                                                   blocker: r["blocker"] as? String))
            }
            ext = ExtensionUpgradeState(installed: installed, stale: stale)
        }
        self.init(runningBuild: running, pendingBuild: wire["pendingBuild"] as? String, heldBy: parsedHolds,
                  notUnderLaunchd: wire["notUnderLaunchd"] as? Bool ?? false, extensionState: ext,
                  runningVersion: wire["runningVersion"] as? String, pendingVersion: wire["pendingVersion"] as? String)
    }
}
