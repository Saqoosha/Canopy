import CryptoKit
import Foundation
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "ExtensionUpdater")

/// Starts a freshly downloaded Claude Code extension in a throwaway shim before Canopy adopts it.
/// It checks activation and the page's `init` request, and runs no CLI. Extension updates that
/// threw during `activate` (#193, #276) or while answering `init` (2.1.332, every new pane blank)
/// would have been stopped here. 2.1.334 waits out its editor-group timeout before the throw, which
/// is longer than this check, so that wait is refused from the log line rather than by silence.
enum ExtensionCanary {
    enum Outcome: Equatable {
        case passed
        case failed(String)
        case undecided
    }

    private static let initRequestId = "canopy-start-check"

    /// What the page sends first. `ready` must come before it: the webview provider is not up earlier.
    private static let initFrames = """
    {"type":"webview_ready"}
    {"type":"webview_message","message":{"type":"request","channelId":"","requestId":"\(initRequestId)","request":{"type":"init"}}}

    """

    static func isReady(stdout: String) -> Bool {
        stdout.split(separator: "\n").contains { line in
            let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return frame?["type"] as? String == "ready"
        }
    }

    /// The verdict so far from the shim's NDJSON stdout: an `error` frame means activation threw,
    /// and the extension answers a thrown `init` with a response of type `error`.
    static func outcome(stdout: String, exitStatus: Int32?) -> Outcome {
        var ready = false
        for line in stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            switch frame["type"] as? String {
            case "ready": ready = true
            case "webview_message":
                guard let envelope = frame["message"] as? [String: Any],
                      let message = envelope["message"] as? [String: Any],
                      message["requestId"] as? String == initRequestId,
                      let response = message["response"] as? [String: Any] else { continue }
                let type = response["type"] as? String ?? "no type"
                if type == "init_response" { return .passed }
                return .failed("the extension could not answer the page's init: \(response["error"] as? String ?? type)")
            case "error": return .failed(frame["message"] as? String ?? "the extension reported an error")
            default: continue
            }
        }
        if let exitStatus {
            return .failed("the extension host exited with status \(exitStatus) before it \(ready ? "answered init" : "was ready")")
        }
        return .undecided
    }

    /// A reason to refuse the extension before it is `ready`, from the host's stderr.
    /// The editor-group line is logged and then the extension sits for 60s, so a timeout
    /// only says it never became ready and never reaches the `onDidChangeShell` throw
    /// that follows the wait. An unknown-API warning is the shim naming a member it
    /// does not have; the extension may catch that and keep going.
    static func startupFailure(stderr: String) -> String? {
        if stderr.contains("Waiting for VS Code to list the editor groups") {
            return "the extension is waiting for an editor group (window.tabGroups.all is empty), so activation stalls for 60s"
        }
        let marker = "Unknown vscode API accessed: "
        guard let range = stderr.range(of: marker) else { return nil }
        let name = stderr[range.upperBound...].prefix { !$0.isNewline }
        let api = name.isEmpty ? "an unnamed one" : String(name)
        return "the extension used a vscode API the shim does not implement: \(api)"
    }

    /// Runs the shim against `extensionDir` with a scratch HOME, so it touches none of the user's
    /// storage, and returns once it answers `init`, fails, or `timeout` passes. Blocks; call off the main thread.
    static func run(extensionDir: URL, nodePath: String, shimPath: String, timeout: TimeInterval = 20) -> Outcome {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("cc-ext-canary-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: scratch) }
        let home = scratch.appendingPathComponent("home")
        let cwd = scratch.appendingPathComponent("cwd")
        let settings = scratch.appendingPathComponent("settings.json")
        do {
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
            // `init` makes the extension run the CLI, which would write to the scratch HOME after it
            // is removed. The wrapper replaces the CLI and exits; `init` is answered without it.
            try Data(#"{"claudeCode.claudeProcessWrapper":"/usr/bin/true"}"#.utf8).write(to: settings)
        } catch {
            return .failed("could not prepare the check: \(error.localizedDescription)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedNodePath(nodePath))
        process.arguments = [shimPath, "--extension-path", extensionDir.path, "--cwd", cwd.path,
                             "--settings-path", settings.path]
        // As a real shim gets it, and pointed away from the user's own Claude config.
        var environment = ShimProcess.scrubbingCanopyAssignedKeys(ProcessInfo.processInfo.environment)
        environment["HOME"] = home.path
        environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        // The check makes no API call, and its stderr is logged in public.
        environment.removeValue(forKey: "ANTHROPIC_API_KEY")
        environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
        process.environment = environment
        let stdin = Pipe()
        // A host that dies right after `ready` must fail the check, not kill Canopy with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        let stderr = Pipe()
        process.standardError = stderr
        let buffer = OutputBuffer()
        let errBuffer = OutputBuffer(keepingLast: 4096)
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { errBuffer.append(data) }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { buffer.append(data) }
        }
        do {
            try process.run()
        } catch {
            return .failed("could not start the extension host: \(error.localizedDescription)")
        }
        // Declared after the scratch folder's defer, so it runs first: the shim is gone before its HOME is.
        defer {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            try? stdin.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                let killAt = Date().addingTimeInterval(2)
                while process.isRunning, Date() < killAt { Thread.sleep(forTimeInterval: 0.05) }
                // SIGTERM is handled in JS, so a shim stuck in synchronous code never sees it.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var askedInit = false
        while Date() < deadline {
            if !process.isRunning {
                // Read what the handler has not delivered yet, so the error frame written just
                // before `exit(1)` decides the verdict rather than the bare status.
                stdout.fileHandleForReading.readabilityHandler = nil
                buffer.append(stdout.fileHandleForReading.readDataToEndOfFile())
                stderr.fileHandleForReading.readabilityHandler = nil
                errBuffer.append(stderr.fileHandleForReading.readDataToEndOfFile())
                return logged(outcome(stdout: buffer.text, exitStatus: process.terminationStatus),
                              stdout: buffer.text, stderr: errBuffer.text)
            }
            let verdict = outcome(stdout: buffer.text, exitStatus: nil)
            if verdict != .undecided { return logged(verdict, stdout: buffer.text, stderr: errBuffer.text) }
            // Before ready only. A warning while answering `init` shows up as that response's error.
            if !askedInit, let problem = startupFailure(stderr: errBuffer.text) {
                return logged(.failed(problem), stdout: buffer.text, stderr: errBuffer.text)
            }
            if !askedInit, isReady(stdout: buffer.text) {
                askedInit = true
                // A failed write means the host is gone, which the next pass reports.
                try? stdin.fileHandleForWriting.write(contentsOf: Data(initFrames.utf8))
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if !askedInit, let problem = startupFailure(stderr: errBuffer.text) {
            return logged(.failed(problem), stdout: buffer.text, stderr: errBuffer.text)
        }
        return logged(.failed("the extension host did not \(askedInit ? "answer init" : "become ready") within \(Int(timeout)) s"),
                      stdout: buffer.text, stderr: errBuffer.text)
    }

    /// The node a version manager's shim (mise, asdf, nvm, Volta) stands for. The shim picks it
    /// from HOME, which the check replaces, so ask under the user's own environment first.
    /// Measured: mise's shim under a scratch HOME exits 1 with "node is not a valid shim".
    static func resolvedNodePath(_ nodePath: String) -> String {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: nodePath)
        probe.arguments = ["-e", "process.stdout.write(process.execPath)"]
        let out = Pipe()
        probe.standardOutput = out
        probe.standardError = FileHandle.nullDevice
        probe.standardInput = FileHandle.nullDevice
        func fallBack(_ why: String) -> String {
            logger.notice("Extension start check: using \(nodePath, privacy: .public) as given (\(why, privacy: .public))")
            return nodePath
        }
        do { try probe.run() } catch { return fallBack("could not run it: \(error.localizedDescription)") }
        let deadline = Date().addingTimeInterval(10)
        while probe.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if probe.isRunning {
            probe.terminate()
            Thread.sleep(forTimeInterval: 0.5)
            if probe.isRunning { kill(probe.processIdentifier, SIGKILL) }
            return fallBack("it did not report its node within 10 s")
        }
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard probe.terminationStatus == 0, path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: path) else {
            return fallBack("it exited \(probe.terminationStatus) without reporting an executable")
        }
        return path
    }

    /// The error frame's `stack` names the extension's file:line, which is what identifies the
    /// API the shim lacks.
    private static func logged(_ verdict: Outcome, stdout: String, stderr: String) -> Outcome {
        guard case .failed = verdict else { return verdict }
        // "exited with status 1" alone does not say why; the host's last words usually do.
        let tail = stderr.suffix(800)
        if !tail.isEmpty { logger.error("Extension start check stderr: \(String(tail), privacy: .public)") }
        for line in stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  frame["type"] as? String == "error", let stack = frame["stack"] as? String else { continue }
            logger.error("Extension start check stack: \(stack, privacy: .public)")
            break
        }
        return verdict
    }

    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        /// Bytes to keep from the end; nil keeps everything. A host that floods stderr is the
        /// kind of update the check exists to refuse, and only the tail is logged.
        private let limit: Int?

        init(keepingLast limit: Int? = nil) { self.limit = limit }

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            data.append(chunk)
            if let limit, data.count > limit { data = Data(data.suffix(limit)) }
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// Compares the VS Marketplace VSIX with the SHA-256 Open VSX publishes for the same version, so a
/// compromised marketplace alone cannot ship a modified extension (as Cursor's did on 2026-10-29).
/// Measured 2026-11-01: both serve byte-identical darwin-arm64 VSIXes for 2.1.312 and 2.1.314.
enum ExtensionCrossCheck {
    enum Verdict: Equatable {
        case match
        case mismatch(published: String)
    }

    /// The hex digest in Open VSX's `.sha256` file, nil when the body is not one.
    static func parsePublished(_ body: String) -> String? {
        guard let token = body.split(whereSeparator: \.isWhitespace).first?.lowercased(),
              token.count == 64, token.allSatisfy(\.isHexDigit) else { return nil }
        return token
    }

    static func verdict(downloaded: String, published: String) -> Verdict {
        downloaded.lowercased() == published ? .match : .mismatch(published: published)
    }

    /// The SHA-256 Open VSX publishes for `version`, nil when it has no such version yet or did not answer.
    static func publishedSHA256(version: String, platform: String) async -> String? {
        guard let metaURL = URL(string: "https://open-vsx.org/api/anthropic/claude-code/\(platform)/\(version)"),
              let meta = await fetch(metaURL),
              let shaURL = sha256URL(metadata: meta, version: version, platform: platform),
              let body = await fetch(shaURL)
        else { return nil }
        return parsePublished(String(decoding: body, as: UTF8.self))
    }

    /// The `.sha256` link in Open VSX's metadata, nil unless it describes exactly this build.
    /// Another build's digest would read as tampering rather than as "cannot check".
    static func sha256URL(metadata: Data, version: String, platform: String) -> URL? {
        guard let json = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              json["version"] as? String == version,
              json["targetPlatform"] as? String == platform,
              let files = json["files"] as? [String: Any],
              let link = (files["sha256"] as? String).flatMap(URL.init(string:)),
              link.scheme == "https"
        else { return nil }
        return link
    }

    private static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode)
        else { return nil }
        return data
    }

    /// Streams the file, since a VSIX runs to tens of MB. Blocks; call off the main thread.
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Removes old extension versions from Canopy's folder, but never the newest one there and never
/// one a running process names on its command line, which covers shims (each later spawns its CLI
/// from `resources/native-binary` inside its own version's folder). A webview that loaded its
/// assets from an older folder is not covered: that path is on no command line.
enum ExtensionCleanup {
    /// Entries of `dir` to delete. The newest version by version order stays (it is what new
    /// sessions use, and an install just made it), and so does any folder whose full path appears
    /// in `psOutput`, whatever arguments surround it. A nil or empty `psOutput` means the process
    /// list could not be read, which is not the same as nothing running: nothing is removed.
    static func removable(installed: [String], in dir: String, psOutput: String?) -> [String] {
        guard let psOutput, !psOutput.isEmpty else { return [] }
        let folders = installed.filter { $0.hasPrefix("anthropic.claude-code-") }
        let newest = folders.max { $0.compare($1, options: .numeric) == .orderedAscending }
        return folders.filter { $0 != newest && !psOutput.contains("\(dir)/\($0)") }
    }

    /// Deletes what `removable` names in Canopy's extensions folder. Blocks on `ps`.
    static func removeUnused() {
        let dir = CCExtension.canopyExtensionsDir
        let installed: [String]
        do {
            installed = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        } catch {
            logger.warning("Extension cleanup skipped: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard let commands = runningCommands() else {
            logger.error("Extension cleanup skipped: the process list could not be read, so versions in use are unknown")
            return
        }
        for name in removable(installed: installed, in: dir.path, psOutput: commands) {
            do {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                logger.notice("Cleaned up old extension: \(name, privacy: .public)")
            } catch {
                logger.warning("Failed to clean up \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// `ps -axo command=`, or nil when it did not run cleanly.
    private static func runningCommands() -> String? {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "command="]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        do { try ps.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        guard ps.terminationStatus == 0, !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
