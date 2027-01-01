import Foundation
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "SessionHistory")

struct SessionEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let timestamp: Date
    let projectDirectory: URL
    /// False when `projectDirectory` is gone and no checkout was found to
    /// reopen it in (`rescueCheckout`); the row stays listed (#221) with
    /// "Copy Session Log Path". Defaulted so loaders other than
    /// `loadAllSessions` need not answer it.
    var canOpen: Bool = true
    /// This session's transcript on disk, when the loader that built the entry
    /// already knew it. `loadAllSessions` does — it walks `.jsonl` files, so
    /// the path IS what it enumerated — which is why the sidebar can offer
    /// "Copy Session Log Path" without a lookup. It must stay free: a context
    /// menu's `@ViewBuilder` is non-escaping, so it runs on every row body
    /// evaluation, and resolving there made a hover repaint cost one
    /// `scanForTranscript` per visible row (~3.2 ms each over 222 folders,
    /// measured) — the use that function's own doc rules out as "always the
    /// fallback, never the primary lookup".
    var logPath: String? = nil
    /// The main checkout a removed worktree's session reopens in, when one was
    /// found (`GitWorktree.checkoutForRemovedWorktree`); `canOpen` is then true.
    /// Opening goes through `ClaudeSessionHistory.directoryToOpen`.
    var rescueCheckout: URL? = nil
    /// When the session started (its first timestamped record), and the first thing a person typed in it.
    /// Filled by `loadAllSessions`; the control API's session list reports them.
    var startedAt: Date? = nil
    var firstPrompt: String? = nil

    var projectName: String { GitWorktree.projectDisplayName(for: projectDirectory) }
}

enum ClaudeSessionHistory {
    private static let claudeDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/projects")

    /// How many sessions the history list holds, counted in rows that
    /// SURVIVE the filters in `loadAllSessions` — never in files read.
    ///
    /// The cap used to be the second thing, and the gap between them widens
    /// the more the machine is used. Automated runs (`entrypoint: "sdk-*"` —
    /// sub-agents, `/security-review`, title generation) each write a JSONL
    /// and are dropped on sight, but a budget spent before the filter is
    /// spent all the same: measured 2026-09-03 over 1,555 openable sessions,
    /// the newest 50 FILES held 41 automated ones and yielded **9 rows**, so
    /// 82% of the list went to sessions that can never be shown. The symptom
    /// is a sidebar that empties as sub-agent use grows, with nothing else to
    /// point at.
    ///
    /// Non-private, with `maxSessionsToScan`, so the probe can assert the one
    /// relationship between them rather than restating either value.
    static let maxSessionsToKeep = 50

    /// Ceiling on files read while collecting `maxSessionsToKeep`, so a
    /// corpus with a poor survival ratio cannot turn one refresh into a walk
    /// of the whole tree.
    ///
    /// Reaching the target costs `1 / ratio` files, and that ratio is a
    /// property of how the machine is used rather than a constant — measured
    /// here at ~18%, so 50 rows cost 275 files and 25.6 MiB of header reads,
    /// against 50 files and 4.2 MiB before. This sits ~1.5× above that walk;
    /// its own worst case, 400 files, is 38.3 MiB. Both `loadAllSessions`
    /// callers `Task.detached`, so none of it is on the main thread —
    /// `loadSessionsFromDir` is the synchronous path, and it is uncapped for
    /// a separate reason argued on `metadataMaxScanSize`.
    ///
    /// Reaching it returns a SHORT list, which is the same silent-shrink
    /// symptom this pair exists to fix, so that case logs rather than passing
    /// unremarked.
    ///
    /// Must exceed `maxSessionsToKeep` — pinned by the probe. At equality the
    /// walk stops at the exact point a run with zero drops would have filled
    /// the list, so any drop at all costs a row, which is the bug above with
    /// a different constant on it. The margin is what absorbs the drops, and
    /// how much margin is enough is the survival ratio measured above.
    static let maxSessionsToScan = 400

    /// Mirrors the current Claude CLI encoding: the path in NFC, then every
    /// UTF-16 code unit that is not an ASCII letter or digit becomes `-`.
    /// Measured on CLI 2.1.286: `u_v` → `u-v`, `大梁川渓谷` → `-----`, `p𠮷q`
    /// → `p--q` (one character, two code units), and an NFD `ジ` → one `-`.
    /// Testing `Character.isLetter` kept kanji and `_`, so those directories
    /// never matched their own transcript folder.
    static func encodePath(_ path: String) -> String {
        encodePath(path, legacyDotAndSpace: false)
    }

    /// Legacy CLI encoding that preserved `.` and spaces inside components.
    /// Still needed because `~/.claude/projects/` contains folders written by older
    /// CLI versions (e.g. `-Users-hiko-Documents-repos-Personal-Canopy Companion`).
    private static func encodePathLegacy(_ path: String) -> String {
        encodePath(path, legacyDotAndSpace: true)
    }

    private static func encodePath(_ path: String, legacyDotAndSpace: Bool) -> String {
        let path = path.precomposedStringWithCanonicalMapping
        func mapUnits<S: StringProtocol>(_ s: S) -> String {
            String(decoding: s.utf16.map { u -> UInt16 in
                switch u {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return u
                // `_` too: older CLIs kept it, and this form only adds a candidate.
                case 0x2E, 0x20, 0x5F: return legacyDotAndSpace ? u : 0x2D
                default: return 0x2D
                }
            }, as: UTF16.self)
        }
        // The Windows CLI encodes its cwd character-for-character — every
        // separator and the drive colon included — so `C:\Users\x` and Git
        // Bash's `C:/Users/x` both land in `C--Users-x`, and a bare drive root
        // `C:\` in `C--` (measured on win4090). The POSIX `split` below
        // collapses repeated and trailing separators, which is right for a
        // real POSIX path but drops the root's trailing separator here and
        // turns `C:/` into `C-`, a folder the CLI never writes.
        if isWindowsDrivePath(path) {
            return mapUnits(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        return "-" + components.map { mapUnits($0) }.joined(separator: "-")
    }

    /// `C:\…` or `C:/…` — a drive letter, a colon, and a separator.
    static func isWindowsDrivePath(_ path: String) -> Bool {
        let s = Array(path.utf8)
        guard s.count >= 3 else { return false }
        let letter = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(s[0])
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(s[0])
        return letter && s[1] == UInt8(ascii: ":")
            && (s[2] == UInt8(ascii: "/") || s[2] == UInt8(ascii: "\\"))
    }

    /// Every folder-name variant that may hold sessions for `path`, in preference order.
    /// Current CLI encoding is tried first; the legacy form is included whenever it
    /// differs — purely lexical, no disk check, which the doc used to claim. Both must
    /// be consulted because users can have sessions written by multiple CLI versions
    /// for the same directory.
    static func encodedFolderCandidates(for path: String) -> [String] {
        let strict = encodePath(path)
        let legacy = encodePathLegacy(path)
        return strict == legacy ? [strict] : [strict, legacy]
    }

    /// True when a transcript for `id` exists under any encoding variant of
    /// `directory` — or, as a fallback, anywhere under `~/.claude/projects`,
    /// for a session that has relocated since it was spawned. On that fallback
    /// `directory` selects nothing — the encoded lookup keyed on it is only a
    /// fast path; see `scanForTranscript`. Used by launch restore to drop sessions whose
    /// JSONL is gone.
    ///
    /// What a restored session with a missing JSONL would actually do is NOT
    /// established, and two rounds of review each replaced one confident
    /// wrong answer with another, so the claim is retired rather than
    /// re-stated. What IS known: invoking the CLI directly with an
    /// unresolvable `--resume` fails loudly (measured on 2.1.217 — exit 1,
    /// `{"subtype":"error_during_execution"}`), but Canopy does not take that
    /// path; the id reaches `extension.js`, and every brand-new Canopy session
    /// runs on a placeholder resumeId with no JSONL and starts a fresh
    /// conversation instead of failing (see `SessionStore.openNew`). Dropping
    /// the pane here means the question never has to be answered. Both
    /// encodings are consulted for the same reason
    /// `encodedFolderCandidates` exists: older CLI versions wrote the other
    /// folder name for the same directory. Since the scan landed that is a
    /// SPEED statement rather than a correctness one — the fallback would find
    /// a legacy-folder transcript anyway.
    static func sessionFileExists(id: String, directory: URL) -> Bool {
        for folder in encodedFolderCandidates(for: directory.path) {
            let url = claudeDir
                .appendingPathComponent(folder)
                .appendingPathComponent("\(id).jsonl")
            if FileManager.default.fileExists(atPath: url.path) { return true }
        }
        return scanForTranscript(sessionId: id) != nil
    }

    /// Find `<sessionId>.jsonl` under any project folder.
    ///
    /// The fallback for a session that MOVED. On CLI 2.1.258 `EnterWorktree`
    /// relocated the whole transcript to the new directory's encoded folder
    /// (2.1.325 no longer does; see `lastRecordCwd`), and the old
    /// folder was left holding only `memory/` (which was all it had left to
    /// hold; a folder with several sessions keeps the ones that did not move).
    /// Every `encodedFolderCandidates` entry for the ORIGINAL directory then
    /// misses, and each of the three lookups that reach here failed on its own,
    /// silently: launch restore (`sessionFileExists`) dropped the session as
    /// unresumable; `ShimProcess.jsonlPath` starved the background-task
    /// reconcile of the file it scans for completion markers and the
    /// init-time `historicToolUseIds` of the file it snapshots;
    /// and `loadUserPrompts` seeded title generation from an empty history.
    ///
    /// The population is every entry under `~/.claude/projects`, wider than
    /// `loadAllSessions`, which additionally skips the folder named `-`, skips
    /// `*observer-sessions`, and requires a UUID filename (the other loaders in
    /// this file apply fewer of those, or none). Deliberate: those
    /// filters exist to shape a LIST, and a lookup by exact id has nothing to
    /// shape — a UUID colliding inside an excluded folder is not a case worth
    /// carrying three more conditions for. It does mean a hit in one of those
    /// folders would be returned as the session's transcript.
    ///
    /// Keyed on the session id, the one thing relocation does not change, so
    /// it needs no signal from the CLI. It gets none either: measured on
    /// 2.1.258 against a real `EnterWorktree` call, the stream-json wire
    /// carries no `relocated` frame and `system/init` is not re-emitted with
    /// the new `cwd`. Note the narrow scope: `init` IS re-emitted on a
    /// mid-session `/model` switch, so "it is emitted once" would be false —
    /// what was measured is that a RELOCATION does not re-emit it.
    ///
    /// Always the fallback, never the primary lookup: one directory listing
    /// plus a `fileExists` per entry and, on a hit, a stat — 193 folders and
    /// ~5 ms here, against at most two stats for the encoded path (strict and
    /// legacy). The `fileExists` is not redundant with the stat and has to come
    /// first: `attributesOfItem` SUCCEEDS on a dangling symlink where
    /// `fileExists` returns false (measured), so the stat alone would return a
    /// path `FileHandle` cannot open — resolvable, and therefore never reaching
    /// the reconcile's bulk-clear escape hatch, which is the same stuck
    /// hourglass the tiebreak below exists to prevent.
    ///
    /// **The scan does not stop at the first hit, because one id can sit in
    /// two folders and `contentsOfDirectory` has no defined order.** Measured
    /// on this machine: of 1,860 transcripts across those 193 folders, one id
    /// exists twice — a 110-byte title-only stub beside the real 13.5 KB
    /// transcript. First-hit-wins would pick either, differently between
    /// calls, and picking the stub is not a cosmetic loss: the background
    /// reconcile would scan a file whose completion markers never arrive, so
    /// the hourglass sticks forever WITH a resolvable path, never reaching
    /// the bulk-clear escape hatch that exists for the unresolvable case.
    /// The most recently MODIFIED copy wins, the same shape as the peer-name
    /// store's newest-`startedAt` rule. It is a heuristic and weaker than that
    /// one: `startedAt` is written once, while an mtime moves on any later
    /// append, so a stale copy that receives a late record after the live
    /// session goes idle would win. On the real duplicate measured here it does
    /// pick the live transcript (stub 17:27, real 17:49).
    static func scanForTranscript(sessionId: String) -> String? {
        guard !sessionId.isEmpty else { return nil }
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(atPath: claudeDir.path) else { return nil }
        var best: (path: String, modified: Date)?
        for folder in folders {
            let path = claudeDir
                .appendingPathComponent(folder)
                .appendingPathComponent("\(sessionId).jsonl").path
            guard fm.fileExists(atPath: path) else { continue }
            // A file whose mtime cannot be read still counts as a hit —
            // `.distantPast` loses every tiebreak but beats returning nil.
            // Stat the RESOLVED path: `fileExists` follows a symlink but
            // `attributesOfItem` does not (which is why it succeeds on a
            // dangling one), so a symlinked transcript would otherwise be
            // ranked by the link's own mtime — frozen while the target grows,
            // losing every tiebreak to a stale real copy.
            let statPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let modified = (try? fm.attributesOfItem(atPath: statPath))?[.modificationDate] as? Date
                ?? .distantPast
            // The path is a second key, not decoration: two mtimes CAN be
            // equal (copies written in the same second, or two unreadable ones
            // both defaulting), and without it those fall back to
            // `contentsOfDirectory` order — the nondeterminism this whole
            // tiebreak exists to remove.
            if best == nil || (modified, path) > (best!.modified, best!.path) {
                best = (path, modified)
            }
        }
        return best?.path
    }

    /// Decode encoded project directory name back to path.
    /// Uses greedy filesystem walk to resolve ambiguous `-` separators.
    /// Matching Sessylph's approach.
    static func decodePath(_ encoded: String) -> String {
        guard encoded.count > 1 else { return "/" }

        let parts = encoded.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        let tokens = Array(parts.dropFirst())

        // Merge empty tokens with next token as dot-prefixed:
        // ["Users", "hiko", "", "config"] → ["Users", "hiko", ".config"]
        var segments: [String] = []
        var i = 0
        while i < tokens.count {
            if tokens[i].isEmpty {
                i += 1
                if i < tokens.count {
                    segments.append("." + tokens[i])
                }
            } else {
                segments.append(tokens[i])
            }
            i += 1
        }

        // Greedy filesystem walk: try joining multiple segments with `-` to find longest match
        let fm = FileManager.default
        var resolved = ""
        i = 0

        while i < segments.count {
            var bestLen = 1
            let maxJ = min(segments.count, i + 6)
            for j in stride(from: maxJ, through: i + 1, by: -1) {
                let component = segments[i..<j].joined(separator: "-")
                let candidate = resolved + "/" + component
                if fm.fileExists(atPath: candidate) {
                    bestLen = j - i
                    break
                }
            }

            if bestLen == 1, !fm.fileExists(atPath: resolved + "/" + segments[i]) {
                let remaining = segments[i...].joined(separator: "-")
                if let entries = try? fm.contentsOfDirectory(atPath: resolved) {
                    let normalized = remaining.replacingOccurrences(of: ".", with: "-")
                    if let match = entries.first(where: {
                        $0.replacingOccurrences(of: ".", with: "-") == normalized
                    }) {
                        resolved += "/" + match
                        break
                    }
                    resolved += "/" + segments[i]
                    i += 1
                    continue
                }
                resolved += "/" + remaining
                break
            }

            let component = segments[i..<(i + bestLen)].joined(separator: "-")
            resolved += "/" + component
            i += bestLen
        }

        return resolved.isEmpty ? "/" : resolved
    }

    /// Load sessions for a specific working directory.
    /// Consults every encoded folder variant (current + legacy) so sessions written
    /// by older CLI versions still surface. Results are deduplicated by session id.
    static func loadSessions(for directory: URL) -> [SessionEntry] {
        var seen = Set<String>()
        var entries: [SessionEntry] = []
        for encoded in encodedFolderCandidates(for: directory.path) {
            let projectDir = claudeDir.appendingPathComponent(encoded)
            for entry in loadSessionsFromDir(projectDir, projectDirectory: directory) where seen.insert(entry.id).inserted {
                entries.append(entry)
            }
        }
        return entries.sorted { $0.timestamp > $1.timestamp }
    }

    /// The newest `keep` sessions of one working directory, newest first, without the ids in
    /// `excluding`. Reads only the transcripts that takes, unlike `loadSessions(for:)`.
    static func loadNewestSessions(for directory: URL, keep: Int, excluding: Set<String>) -> [SessionEntry] {
        let fm = FileManager.default
        var seen = excluding
        var candidates: [(url: URL, sessionId: String, modDate: Date)] = []
        for encoded in encodedFolderCandidates(for: directory.path) {
            let files = (try? fm.contentsOfDirectory(at: claudeDir.appendingPathComponent(encoded),
                                                     includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                let sessionId = file.deletingPathExtension().lastPathComponent
                guard UUID(uuidString: sessionId) != nil, seen.insert(sessionId).inserted else { continue }
                let modDate = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                candidates.append((file, sessionId, modDate ?? .distantPast))
            }
        }
        candidates.sort { $0.modDate > $1.modDate }
        return selectNewest(candidates, keep: keep, scanLimit: maxSessionsToScan) { candidate -> SessionEntry? in
            let metadata = cachedMetadata(path: candidate.url.path, modified: candidate.modDate)
            guard !metadata.isBackgroundScheduled, !metadata.isAutomated else { return nil }
            return SessionEntry(id: candidate.sessionId,
                                title: SessionTitleStore.title(forSessionId: candidate.sessionId) ?? metadata.title,
                                timestamp: candidate.modDate, projectDirectory: directory)
        }.kept
    }

    /// Load sessions across all projects, sorted by most recent.
    /// Collects file metadata first (no file reads), sorts by date, then
    /// parses headers newest-first until `maxSessionsToKeep` sessions have
    /// SURVIVED the filters below — bounded by `maxSessionsToScan`. Search
    /// passes `.max` for both to read every session on disk.
    static func loadAllSessions(keep: Int = maxSessionsToKeep, scanLimit: Int = maxSessionsToScan) -> [SessionEntry] {
        guard FileManager.default.fileExists(atPath: claudeDir.path) else { return [] }

        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(atPath: claudeDir.path) else { return [] }

        // Phase 1: collect all JSONL file metadata (no content reads)
        var candidates: [(path: String, modDate: Date, sessionId: String, projectEncoded: String)] = []

        for projectEncoded in projectDirs {
            guard projectEncoded != "-" else { continue }
            // Skip claude-mem observer sessions (auto-created by hooks, not user sessions)
            guard !projectEncoded.hasSuffix("observer-sessions") else { continue }

            let projectPath = claudeDir.path + "/" + projectEncoded
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectPath, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let files = try? fm.contentsOfDirectory(atPath: projectPath) else { continue }

            for file in files where file.hasSuffix(".jsonl") {
                let sessionId = String(file.dropLast(6))
                guard UUID(uuidString: sessionId) != nil else { continue }

                let filePath = projectPath + "/" + file
                guard let attrs = try? fm.attributesOfItem(atPath: filePath),
                      let modDate = attrs[.modificationDate] as? Date
                else { continue }

                candidates.append((filePath, modDate, sessionId, projectEncoded))
            }
        }

        // Phase 2 + 3: newest first, then read headers until enough rows
        // SURVIVE — the drops below are what the budget must not be spent on.
        // Each survivor resolves its on-disk project dir via
        // `resolveProjectPath` (extracted cwd vs storage-folder encoding).
        candidates.sort { $0.modDate > $1.modDate }

        // An uncapped scan fills the metadata cache in parallel first. Serially,
        // a cold cache took 20.7 s for 3,890 transcripts (2026-11-16).
        // One at a time: a second scan waits, then finds the cache warm instead
        // of reading the same cold files alongside the first.
        if keep >= candidates.count, scanLimit >= candidates.count {
            let files = candidates.map { ($0.path, $0.modDate) }
            prefillLock.withLock {
                DispatchQueue.concurrentPerform(iterations: files.count) { i in
                    autoreleasepool { _ = cachedMetadata(path: files[i].0, modified: files[i].1) }
                }
            }
        }

        let selection = selectNewest(
            candidates,
            keep: keep,
            scanLimit: scanLimit
        ) { candidate -> SessionEntry? in
            let metadata = cachedMetadata(path: candidate.path, modified: candidate.modDate)
            guard !metadata.isBackgroundScheduled, !metadata.isAutomated else { return nil }
            let projectPath = resolveProjectPath(
                extractedCwd: metadata.cwd,
                projectEncoded: candidate.projectEncoded
            )
            // One stat, two consumers: whether the row survives at all, and
            // whether it can be opened once it has.
            let projectExists = fm.fileExists(atPath: projectPath)
            guard shouldKeepSession(
                projectExists: projectExists,
                projectPath: projectPath
            ) else { return nil }
            let title = SessionTitleStore.title(forSessionId: candidate.sessionId)
                ?? metadata.title

            return SessionEntry(
                id: candidate.sessionId,
                title: title,
                timestamp: candidate.modDate,
                projectDirectory: URL(fileURLWithPath: projectPath),
                canOpen: projectExists,
                logPath: candidate.path,
                startedAt: metadata.startedAt,
                firstPrompt: metadata.firstPrompt
            )
        }

        // Stopping EARLY is the whole signal: a walk that reached the end of
        // the candidates read everything there was, and a short list then just
        // means the disk holds nothing more. `scanned >= maxSessionsToScan`
        // cannot tell those apart when the corpus happens to be exactly that
        // size, which is the distinction `selectNewest` returns `scanned` for.
        if selection.kept.count < keep, selection.scanned < candidates.count {
            logger.notice("""
                Session scan hit its ceiling: \(selection.scanned, privacy: .public) files read, \
                \(selection.kept.count, privacy: .public) of \(keep, privacy: .public) rows kept, \
                \(candidates.count, privacy: .public) candidates on disk
                """)
        }

        return withRescueCheckouts(selection.kept, knownCheckouts: RecentDirectories.load())
    }

    /// Marks the rows of removed worktrees that can reopen in their main
    /// checkout, judged against the openable rows' folders plus `knownCheckouts`.
    /// A row needs its `logPath`: that is the file `directoryToOpen` moves.
    static func withRescueCheckouts(
        _ entries: [SessionEntry], knownCheckouts extra: [URL],
        isCheckout: (URL) -> Bool = { GitWorktree.isMainCheckout($0) },
        recordedOrigin: (URL) -> String? = { GitWorktree.recordedOrigin(of: $0) }
    ) -> [SessionEntry] {
        let known = entries.filter(\.canOpen).map(\.projectDirectory) + extra
        // Each known checkout's real path once per list, not once per removed row.
        var realPaths: [URL: String] = [:]
        let cachedRealPath: (URL) -> String = { url in
            if let cached = realPaths[url] { return cached }
            let resolved = GitWorktree.realPath(of: url)
            realPaths[url] = resolved
            return resolved
        }
        return entries.map { entry in
            guard !entry.canOpen, entry.logPath != nil,
                  let checkout = GitWorktree.checkoutForRemovedWorktree(
                      entry.projectDirectory, knownCheckouts: known, isCheckout: isCheckout,
                      realPath: cachedRealPath, recordedOrigin: recordedOrigin)
            else { return entry }
            var rescued = entry
            rescued.rescueCheckout = checkout
            rescued.canOpen = true
            return rescued
        }
    }

    /// The folder to open a listed session in: its own while it exists, else
    /// the checkout its removed worktree hung off — after moving the transcript
    /// into that checkout's project folder, because the extension renders only
    /// from the cwd's folders (and `git worktree list`), and a removed worktree
    /// is in neither. `knownCheckouts` covers a row listed before its worktree
    /// went away. Idempotent: the GUI and the daemon both call it. Nil when
    /// neither works.
    static func directoryToOpen(_ entry: SessionEntry, knownCheckouts: [URL] = []) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: entry.projectDirectory.path) { return entry.projectDirectory }
        var entry = entry
        if entry.rescueCheckout == nil {
            entry.canOpen = false
            entry = withRescueCheckouts([entry], knownCheckouts: knownCheckouts)[0]
        }
        guard let checkout = entry.rescueCheckout, let source = entry.logPath else { return nil }
        // The CLI files a cwd's transcripts under the current encoding; a legacy folder is not read for it.
        let destFolder = claudeDir.appendingPathComponent(encodePath(checkout.path))
        let dest = destFolder.appendingPathComponent("\(entry.id).jsonl")
        if fm.fileExists(atPath: dest.path), source != dest.path, fm.fileExists(atPath: source) {
            // Only something writing the old path after a move does this; the checkout's copy is the one opened.
            logger.error("Session \(entry.id, privacy: .public) has a transcript in both its worktree's and its checkout's folder")
        } else if !fm.fileExists(atPath: dest.path) {
            guard fm.fileExists(atPath: source) else {
                logger.error("Session \(entry.id, privacy: .public)'s transcript is gone from where it was listed")
                return nil
            }
            do {
                try fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
                try fm.moveItem(atPath: source, toPath: dest.path)
                logger.notice("Moved session \(entry.id, privacy: .public)'s transcript to its checkout's project folder")
            } catch where fm.fileExists(atPath: dest.path) {
                // Another Canopy moved it first.
            } catch {
                logger.error("Could not move session \(entry.id, privacy: .public)'s transcript: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        // Subagent transcripts and tool results live beside the log, under its id;
        // moved on their own so an earlier half-done move is finished here.
        let siblings = (source as NSString).deletingPathExtension
        let destSiblings = destFolder.appendingPathComponent(entry.id).path
        if fm.fileExists(atPath: siblings), !fm.fileExists(atPath: destSiblings) {
            do {
                try fm.moveItem(atPath: siblings, toPath: destSiblings)
            } catch {
                logger.error("Could not move session \(entry.id, privacy: .public)'s subagent folder: \(error.localizedDescription, privacy: .public)")
            }
        }
        return checkout
    }

    /// Whether `sessionId`'s transcript is filed under `dir`'s own project folders, without the store-wide scan.
    static func isFiled(sessionId: String, under dir: URL) -> Bool {
        encodedFolderCandidates(for: dir.path).contains {
            FileManager.default.fileExists(atPath: claudeDir.appendingPathComponent("\($0)/\(sessionId).jsonl").path)
        }
    }

    private typealias Metadata = (title: String, cwd: String?, isBackgroundScheduled: Bool, isAutomated: Bool, startedAt: Date?, firstPrompt: String?)
    nonisolated(unsafe) private static var metadataCache: [String: (modified: Date, metadata: Metadata)] = [:]
    private static let metadataCacheLock = NSLock()
    private static let prefillLock = NSLock()

    /// `extractMetadata` memoized on (path, mtime). The uncapped search scan
    /// reads every header — measured 6.4–7.0 s for 2,729 files — so only the
    /// files that changed since the last scan are read again.
    private static func cachedMetadata(path: String, modified: Date) -> Metadata {
        metadataCacheLock.lock()
        let hit = metadataCache[path]
        metadataCacheLock.unlock()
        if let hit, hit.modified == modified { return hit.metadata }
        // A file that failed to open is not cached, so the next scan retries it.
        guard let metadata = extractMetadataIfReadable(fromPath: path) else { return unreadableMetadata }
        metadataCacheLock.lock()
        metadataCache[path] = (modified, metadata)
        metadataCacheLock.unlock()
        return metadata
    }

    /// Walk `candidates` in order, keeping whatever `evaluate` accepts, and
    /// stop at whichever comes first: `keep` accepted, or `scanLimit`
    /// evaluated.
    ///
    /// The first of those two is the whole point, and it is the half a
    /// `prefix(keep)` placed ahead of the filter silently gets wrong: that
    /// stops on items READ, so every rejected item costs a row. `scanLimit`
    /// only bounds the damage when nearly everything is rejected.
    ///
    /// Pure, and generic at both ends, so the probe can pin that contract
    /// with a synthetic predicate rather than a `~/.claude/projects/` tree.
    /// `scanned` comes back because "short list" and "short list because we
    /// gave up" are different states, and only the caller can say which one
    /// deserves a log line.
    static func selectNewest<Candidate, Kept>(
        _ candidates: [Candidate],
        keep: Int,
        scanLimit: Int,
        evaluate: (Candidate) -> Kept?
    ) -> (kept: [Kept], scanned: Int) {
        var kept: [Kept] = []
        var scanned = 0
        for candidate in candidates {
            if kept.count >= keep || scanned >= scanLimit { break }
            scanned += 1
            if let value = evaluate(candidate) { kept.append(value) }
        }
        return (kept, scanned)
    }

    /// Walk every JSONL across `~/.claude/projects/` and return a map of
    /// local session id → cloud session id, populated from `teleported-from`
    /// header lines. Used by the sidebar to dedupe cloud rows that have
    /// already been teleported into local sessions.
    ///
    /// Cheap: reads only the last 64 KB of each file — `saveSession` writes
    /// `teleported-from` after the messages, so it lives at the tail. See
    /// `extractTeleportedFrom`.
    static func loadTeleportedFromMap() -> [String: String] {
        guard FileManager.default.fileExists(atPath: claudeDir.path) else { return [:] }
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(atPath: claudeDir.path) else { return [:] }
        var map: [String: String] = [:]

        for projectEncoded in projectDirs {
            guard projectEncoded != "-" else { continue }
            let projectPath = claudeDir.path + "/" + projectEncoded
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectPath, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let files = try? fm.contentsOfDirectory(atPath: projectPath) else { continue }

            for file in files where file.hasSuffix(".jsonl") {
                let sessionId = String(file.dropLast(6))
                guard UUID(uuidString: sessionId) != nil else { continue }
                let filePath = projectPath + "/" + file
                guard let cloudId = extractTeleportedFrom(at: filePath) else { continue }
                map[sessionId] = cloudId
            }
        }
        return map
    }

    /// Scan a JSONL file's TAIL for a `teleported-from` header line and
    /// return the cloud session id (`remoteSessionId`) if present.
    ///
    /// The CC extension writes `teleported-from` AFTER messages and the
    /// summary in `c1.saveSession`, so it's always within the last few KB
    /// of the file. We read just the tail (~64 KB) for speed — reading
    /// every full JSONL across 300+ files would block startup.
    private static func extractTeleportedFrom(at path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        // Get file size to seek to tail.
        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return nil
        }
        let tailLength: UInt64 = 65_536 // 64 KB
        let offset = fileSize > tailLength ? fileSize - tailLength : 0
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return nil
        }
        guard let chunk = try? handle.readToEnd(),
              let text = String(data: chunk, encoding: .utf8) else { return nil }

        // Skip the first (partial) line if we didn't start at offset 0.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let startIndex = offset == 0 ? 0 : 1
        guard startIndex < lines.count else { return nil }
        for rawLine in lines[startIndex...].reversed() {
            guard rawLine.contains("teleported-from") else { continue }
            guard let lineData = rawLine.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  parsed["type"] as? String == "teleported-from",
                  let remoteId = parsed["remoteSessionId"] as? String
            else { continue }
            return remoteId
        }
        return nil
    }

    // MARK: - Internal

    private static func loadSessionsFromDir(_ projectDir: URL, projectDirectory: URL) -> [SessionEntry] {
        guard FileManager.default.fileExists(atPath: projectDir.path) else { return [] }

        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: projectDir, includingPropertiesForKeys: [.contentModificationDateKey]
            )
            let jsonlFiles = contents.filter { $0.pathExtension == "jsonl" }

            var entries: [SessionEntry] = []
            for file in jsonlFiles {
                let sessionId = file.deletingPathExtension().lastPathComponent
                if sessionId.hasPrefix("agent-") { continue }
                guard UUID(uuidString: sessionId) != nil else { continue }

                let metadata = extractMetadata(fromPath: file.path)
                guard !metadata.isBackgroundScheduled, !metadata.isAutomated else { continue }

                let title = SessionTitleStore.title(forSessionId: sessionId)
                    ?? metadata.title
                let mtime: Date
                do {
                    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                    mtime = attrs[.modificationDate] as? Date ?? Date.distantPast
                } catch {
                    logger.warning("Failed to get attributes for \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    mtime = Date.distantPast
                }

                entries.append(SessionEntry(
                    id: sessionId,
                    title: title,
                    timestamp: mtime,
                    projectDirectory: projectDirectory
                ))
            }
            return entries.sorted { $0.timestamp > $1.timestamp }
        } catch {
            logger.error("Failed to read sessions: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// User-typed prompts from a session JSONL, for seeding title-generation
    /// context on resume. Skips meta records, slash-command wrappers, and
    /// tool-result-only user lines. Callers cap the result (see
    /// `ShimProcess.trimmedPromptHistory`).
    /// `allowRelocationScan` is the caller's answer to "is this session's
    /// transcript on THIS machine at all". An SSH session's is not, so the
    /// scan is guaranteed to miss — and worse than wasted: a teleported
    /// session, or one that used to run locally, leaves a local transcript
    /// under the SAME id, and the scan would seed a remote session's titles
    /// from it. `ShimProcess` passes `remoteHost == nil`, the same gate its
    /// neighbouring lookups already carry.
    static func loadUserPrompts(
        sessionId: String, directory: URL, allowRelocationScan: Bool = true
    ) -> [String] {
        let fm = FileManager.default
        for encoded in encodedFolderCandidates(for: directory.path) {
            let candidate = claudeDir
                .appendingPathComponent(encoded)
                .appendingPathComponent("\(sessionId).jsonl").path
            if fm.fileExists(atPath: candidate) {
                return loadUserPrompts(atPath: candidate)
            }
        }
        // Same relocation fallback the other lookups take — see
        // `scanForTranscript`. This one is the title generator's only seed, so
        // without it a session that entered a worktree names itself from an
        // empty history, which is the vacuous-title failure the title-
        // generation learnings describe.
        guard allowRelocationScan,
              let moved = scanForTranscript(sessionId: sessionId) else { return [] }
        return loadUserPrompts(atPath: moved)
    }

    /// Bounded read: session JSONLs grow to tens of MB and this runs in
    /// `ShimProcess.init` on the main thread (`loadTeleportedFromMap` bounds
    /// itself the same way, at a 64KB tail). Head chunk keeps the first prompt
    /// (the session's goal), tail chunk keeps the recent ones.
    ///
    /// **This is still a byte window, and `extractMetadata` is no longer one.**
    /// The loss needs the file to exceed `chunkSize * 2` (or the branch below
    /// reads it whole) *and* no prompt-yielding user record inside the first
    /// `chunkSize` — note "prompt-yielding", not "present": `parseUserPrompts`
    /// filters meta and `<command-` lines, so a record can be in the window and
    /// still contribute nothing. Measured over the openable sessions, 41 of
    /// 1,049 lose their first prompt here, 24 of them among the 31 that
    /// escalate in `extractMetadata`; the `/security-review` file that prompted
    /// the rewrite is not one of them, at 240,633 bytes it is read whole. Left
    /// alone deliberately: this feeds title generation rather than
    /// the sidebar's automated-session filter, so it is a different symptom
    /// and deserves its own change rather than a widening of that one.
    static func loadUserPrompts(atPath path: String) -> [String] {
        let chunkSize = 131_072
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd() else { return [] }

        if fileSize <= UInt64(chunkSize * 2) {
            guard (try? handle.seek(toOffset: 0)) != nil,
                  let data = try? handle.readToEnd()
            else { return [] }
            return parseUserPrompts(String(decoding: data, as: UTF8.self))
        }

        guard (try? handle.seek(toOffset: 0)) != nil,
              let headData = try? handle.read(upToCount: chunkSize)
        else { return [] }
        let headPrompts = parseUserPrompts(String(decoding: headData, as: UTF8.self))
        // Tail starts one byte early so dropping through the first newline is
        // always legitimate: if the nominal window boundary happens to land
        // exactly on a line start, that extra byte is the previous line's
        // terminator and the full boundary line survives. Head may end
        // mid-line (the partial line fails JSON parse and is skipped).
        guard (try? handle.seek(toOffset: fileSize - UInt64(chunkSize) - 1)) != nil,
              let tailData = try? handle.readToEnd()
        else { return headPrompts }
        var tail = String(decoding: tailData, as: UTF8.self)
        if let newline = tail.firstIndex(of: "\n") {
            tail = String(tail[tail.index(after: newline)...])
        }
        let tailPrompts = parseUserPrompts(tail)
        guard let first = headPrompts.first else { return tailPrompts }
        return [first] + tailPrompts
    }

    /// What a `user` record (a JSONL line or a live frame) is to a reader of the conversation.
    enum UserRecordKind: Equatable {
        /// A prompt a person sent: typed in a pane, from the phone, or through the control API.
        case prompt(String)
        /// Canopy's own prompt-cache refresh.
        case keepAlive
        /// Text the CLI or a tool wrote (a slash-command wrapper, a task notification, …).
        case other
        /// Not a new turn: tool results, meta records, empty text.
        case continuation
    }

    /// Classifies a `user` record; nil for any other record type.
    nonisolated static func classifyUserRecord(_ json: [String: Any]) -> UserRecordKind? {
        guard json["type"] as? String == "user" else { return nil }
        guard json["isMeta"] as? Bool != true, let message = json["message"] as? [String: Any] else { return .continuation }
        if json["isCompactSummary"] as? Bool == true { return .other }
        var extracted: String?
        if let content = message["content"] as? String {
            extracted = content
        } else if let contentArr = message["content"] as? [[String: Any]] {
            // Text blocks only — tool_result blocks have no top-level "text".
            let joined = contentArr
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            if !joined.isEmpty { extracted = joined }
        }
        let trimmed = (extracted ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .continuation }
        // Canopy's own prompt-cache keep-alive. It is a REAL user record in
        // the JSONL, so a session kept warm overnight is dominated by refreshes.
        // Derived from the constant so the two cannot drift.
        if trimmed.hasPrefix(KeepAliveGate.promptPrefix) { return .keepAlive }
        // `<command-` covers both `<command-message>` (line 1 of a
        // slash-command record) and `<command-name>`.
        let otherPrefixes = [
            "Caveat:", "<command-", "<local-command",
            "<task-notification", "<system-reminder", JobWatcher.wakePrefix,
            "[Request interrupted",
            "This session is being continued",
        ]
        if otherPrefixes.contains(where: { trimmed.hasPrefix($0) }) { return .other }
        return .prompt(trimmed)
    }

    private static func parseUserPrompts(_ text: String) -> [String] {
        var prompts: [String] = []
        for line in text.split(separator: "\n") {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  case .prompt(var trimmed) = classifyUserRecord(json)
            else { continue }
            // Pasted-image placeholders: strip the tokens but keep the user's
            // words ("[Image #1] fix this layout" → "fix this layout"); a
            // placeholder-only prompt becomes empty and is skipped.
            if trimmed.contains("[Image #") {
                trimmed = trimmed
                    .replacingOccurrences(of: #"\[Image #\d+\]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
            }
            prompts.append(String(trimmed.prefix(500)))
        }
        return prompts
    }

    /// True when the JSONL was created by Claude Code's scheduled-task runner
    /// (`queue-operation` / `enqueue` whose `content` contains `<scheduled-task`).
    static func isBackgroundScheduledSession(atPath path: String) -> Bool {
        extractMetadata(fromPath: path).isBackgroundScheduled
    }

    /// True when the JSONL was created by a non-interactive `claude -p` / SDK run
    /// (`entrypoint: "sdk-*"` — sdk-cli, sdk-py, sdk-ts) — memory observers,
    /// `/ship-it` sub-agents, plugin background reviews, etc.
    static func isAutomatedSession(atPath path: String) -> Bool {
        extractMetadata(fromPath: path).isAutomated
    }

    /// The sidebar row's label before `SessionTitleStore` gets a say: the
    /// first prompt the user typed, else the first user record's raw text,
    /// else `"Untitled"`. The CLI's `ai-title`
    /// records are not read; see `HeaderScanner.consume`. Exposed for the
    /// sidebar logic probe.
    static func title(atPath path: String) -> String {
        extractMetadata(fromPath: path).title
    }

    /// The session's *current* cwd — the directory the CLI would resume into.
    /// Prefers the latest `relocated` event's `relocatedCwd` over the initial
    /// `cwd` field. Exposed for the sidebar logic probe.
    static func cwd(atPath path: String) -> String? {
        extractMetadata(fromPath: path).cwd
    }

    /// The last `relocated` record's `relocatedCwd` among the whole lines from `offset` on, and the
    /// offset after the last whole line read. Unlike `cwd(atPath:)` this is not a bounded window, so
    /// a record the tail has scrolled past is still found; callers keep `end` and pass it back.
    /// A file shorter than `offset` was replaced and is read from the start (`end` then comes back lower).
    static func lastRelocatedCwd(atPath path: String, from offset: UInt64 = 0) -> (cwd: String?, end: UInt64) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, offset) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var end = offset <= size ? offset : 0
        guard (try? handle.seek(toOffset: end)) != nil else { return (nil, offset) }
        let marker = Array("relocatedCwd".utf8)
        var carry = Data()
        var found: String?
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            // `carry` holds no newline, so only the new bytes need searching.
            let chunkStart = carry.endIndex
            carry.append(chunk)
            guard let lastNewline = carry[chunkStart...].lastIndex(of: 0x0A) else { continue }
            let complete = carry[carry.startIndex...lastNewline]
            end += UInt64(complete.count)
            // Search once per chunk and split into lines only on a hit.
            if contains(complete, marker) {
                for line in complete.split(separator: 0x0A) where contains(line, marker) {
                    if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       json["type"] as? String == "relocated",
                       let value = json["relocatedCwd"] as? String, !value.isEmpty {
                        found = value
                    }
                }
            }
            carry = Data(carry[carry.index(after: lastNewline)...])
        }
        return (found, end)
    }

    /// The top-level `cwd` of the transcript's last record that has one, and the `relocatedCwd` of a
    /// `relocated` record written after it, if any. See `ShimProcess.branchDirectory` for why both.
    /// Reads the tail and widens once when the window holds no record carrying `cwd`.
    static func lastRecordCwd(atPath path: String) -> RecordCwd? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        for window: UInt64 in [64 << 10, 4 << 20] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
            if let found = lastRecordCwd(in: data, startsAtLineBoundary: start == 0) { return found }
            if start == 0 { break }
        }
        return nil
    }

    struct RecordCwd: Equatable {
        var cwd: String
        var relocatedAfter: String?
    }

    /// Parses whole lines from the end. Only the top-level keys count: nested objects such as
    /// `wireIngestContext` carry their own `cwd` (measured in 102 of 300 recent transcripts).
    static func lastRecordCwd(in data: Data, startsAtLineBoundary: Bool) -> RecordCwd? {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if !startsAtLineBoundary, !lines.isEmpty { lines.removeFirst() }
        let marker = Array("Cwd\":".utf8), cwdMarker = Array("\"cwd\":".utf8)
        var relocatedAfter: String?
        for line in lines.reversed() where contains(line, cwdMarker) || contains(line, marker) {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if json["type"] as? String == "relocated" {
                if relocatedAfter == nil, let moved = json["relocatedCwd"] as? String, !moved.isEmpty {
                    relocatedAfter = moved
                }
            } else if let cwd = json["cwd"] as? String, !cwd.isEmpty {
                return RecordCwd(cwd: cwd, relocatedAfter: relocatedAfter)
            }
        }
        return nil
    }

    private static func contains(_ data: Data, _ marker: [UInt8]) -> Bool {
        data.withUnsafeBytes { bytes in
            marker.withUnsafeBytes { needle in
                guard let base = bytes.baseAddress, bytes.count >= needle.count else { return false }
                return memmem(base, bytes.count, needle.baseAddress, needle.count) != nil
            }
        }
    }

    /// The model and permission mode a session last ran with, as its transcript records them:
    /// `message.model` on the last assistant record (`<synthetic>`, the CLI's id for a reply no
    /// model wrote, is skipped) and `permissionMode` on the last user record. What the control
    /// API's resume inherits. Effort is not recorded in a transcript.
    struct LaunchSettings: Equatable {
        var model: String?
        var permissionMode: PermissionMode?
    }

    /// `lastLaunchSettings(in:)` over the transcript's tail; a window missing either field is widened once.
    /// `permissionMode` is only on typed-prompt records, so a long agentic turn can push it past 1 MB.
    static func lastLaunchSettings(atPath path: String) -> LaunchSettings {
        guard let handle = FileHandle(forReadingAtPath: path) else { return LaunchSettings() }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var found = LaunchSettings()
        for window: UInt64 in [1 << 20, 8 << 20] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { break }
            found = lastLaunchSettings(in: data, startsAtLineBoundary: start == 0)
            if (found.model != nil && found.permissionMode != nil) || start == 0 { break }
        }
        return found
    }

    /// The pure half of `lastLaunchSettings(atPath:)`. A window that starts mid-file drops its
    /// first line, which is a fragment; an unterminated last line is parsed: it may be a whole record
    /// still missing its newline, and a fragment never parses.
    static func lastLaunchSettings(in data: Data, startsAtLineBoundary: Bool) -> LaunchSettings {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if !startsAtLineBoundary, !lines.isEmpty { lines.removeFirst() }
        var found = LaunchSettings()
        // The last user record carrying a mode decides it, even one this build does not know.
        var modeDecided = false
        for line in lines.reversed() {
            if found.model != nil && modeDecided { break }
            guard !line.isEmpty, let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch json["type"] as? String {
            case "assistant" where found.model == nil:
                if let model = (json["message"] as? [String: Any])?["model"] as? String,
                   !model.isEmpty, model != "<synthetic>" {
                    found.model = model
                }
            case "user" where !modeDecided:
                if let raw = json["permissionMode"] as? String {
                    found.permissionMode = PermissionMode(rawValue: raw)
                    modeDecided = true
                }
            default:
                break
            }
        }
        return found
    }

    /// The login a session began on, from its last `session-owner` record. The CLI repeats the
    /// record: the last 256 KB held one in all 368 of the 400 newest transcripts that had any (2027-01-01).
    static func ownerLogin(atPath path: String) -> ClaudeLogin? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 256 << 10
        guard (try? handle.seek(toOffset: size > window ? size - window : 0)) != nil,
              let data = try? handle.readToEnd() else { return nil }
        return ownerLogin(in: data)
    }

    static func ownerLogin(in data: Data) -> ClaudeLogin? {
        let marker = Data(#""session-owner""#.utf8)
        for line in data.split(separator: 0x0A).reversed() where line.range(of: marker) != nil {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  json["type"] as? String == "session-owner" else { continue }
            return ClaudeLogin(json)
        }
        return nil
    }

    /// Whether a session whose resolved project directory is GONE should still
    /// appear in the list. `loadAllSessions` otherwise drops any session whose
    /// project path fails `fileExists`, which hid readable sessions launched in
    /// a git worktree that was later removed as normal post-merge cleanup: the
    /// launch cwd is gone, but the transcript still sits under the worktree's
    /// encoded `~/.claude/projects` folder, and a plain `cd` back to the repo
    /// writes no CLI `relocated` record, so `resolveProjectPath` can only
    /// return the dead worktree path. The row still labels correctly —
    /// `GitWorktree.projectDisplayName` derives `<repo> · <branch>` from that
    /// path lexically, no `fileExists`.
    ///
    /// Reopening, when a checkout is found, is `withRescueCheckouts` / `directoryToOpen`.
    ///
    /// Kept iff the missing directory is a recognized worktree layout. A
    /// genuinely dead project — a deleted repo, an unmounted drive — is not one
    /// of those layouts and stays filtered, so the list is not flooded with
    /// junk. Pure and lexical (`isManagedWorktree` is path-shape only), so the
    /// probe pins it without a `~/.claude/projects` tree.
    static func keepsSessionWithMissingProject(at projectPath: String) -> Bool {
        GitWorktree.isManagedWorktree(URL(fileURLWithPath: projectPath))
    }

    /// The keep decision `loadAllSessions` applies per candidate. Lifted out of
    /// the call-site `guard` so the probe can pin the `exists || worktree`
    /// composition — the extraction seam a pure helper otherwise leaves
    /// untested (flipping `||` to `&&`, or dropping the second term, would
    /// silently defeat the whole change). `projectExists` is the caller's
    /// `fileExists` result.
    static func shouldKeepSession(projectExists: Bool, projectPath: String) -> Bool {
        projectExists || keepsSessionWithMissingProject(at: projectPath)
    }

    /// Resolve the on-disk project directory for a session, given the extracted
    /// cwd (may be stale after middle-gap relocations, or encoding-drifted for
    /// non-ASCII paths) and the JSONL's storage folder (authoritative for the
    /// CLI's current resume location). Exposed for the sidebar logic probe.
    ///
    /// Agreement (extracted cwd's encoded form matches `projectEncoded`) trusts
    /// the extracted cwd. Mismatch covers two cases: a middle-gap relocation
    /// the head+tail scan missed, or CLI encoding that disagrees with our
    /// `encodePath` (e.g. non-ASCII Unicode normalization drift). Prefer the
    /// decoded storage folder when it resolves on disk (relocation); otherwise
    /// fall back to the extracted cwd — a real path is better than a
    /// synthesized decode that no longer exists.
    static func resolveProjectPath(
        extractedCwd: String?,
        projectEncoded: String,
        fileManager: FileManager = .default
    ) -> String {
        if let cwd = extractedCwd,
           encodedFolderCandidates(for: cwd).contains(projectEncoded)
        {
            return cwd
        }
        let decoded = decodePath(projectEncoded)
        if fileManager.fileExists(atPath: decoded) {
            return decoded
        }
        if let cwd = extractedCwd {
            return cwd
        }
        return decoded
    }

    /// Bytes requested on the first read of every session, and the size of
    /// each escalation chunk after it — a smaller file reads less. Sized so
    /// large base64 image attachments don't push the header records past it.
    /// Non-private for the same reason as `metadataMaxScanSize`.
    /// Also the SSH remote scan's window, interpolated into the script
    /// `RemoteSessionHistory.remoteScript` builds — which is the second reason
    /// this is non-private. There it is the FIRST window rather than the only
    /// one: that path escalates to `metadataMaxScanSize` on the same signal
    /// this one does, so tuning this down costs a round trip there rather than
    /// widening a filter gap.
    static let metadataHeadSize = 131_072

    /// Ceiling on the escalated scan (see `extractMetadata`) — sixteen head
    /// chunks.
    ///
    /// **Measure this against the files the loaders can actually open, and
    /// nothing else — every wrong answer this comment has carried came from
    /// measuring a different set.** Both walk exactly two levels
    /// (`~/.claude/projects/<encoded>/<uuid>.jsonl`), so nested `subagents/`
    /// trees never appear; `loadAllSessions` additionally skips a directory
    /// named `-` and any name ending `observer-sessions`, and both require a
    /// UUID filename, which is what excludes `agent-*.jsonl`. Miss the `-`
    /// skip alone and the population grows by 284 files and the answer below
    /// changes. Measured 2026-08-13 over the resulting 1,047 files: 31
    /// escalate past one head chunk, **every one of them closes its header
    /// inside the ceiling**, and the largest needs **1,056,552 bytes** — so
    /// this ceiling carries 1.98× the largest real header.
    ///
    /// It is not tightened toward that figure because the same CLI mechanism
    /// writes far larger headers in files these loaders happen not to open:
    /// 1,829,543 bytes in a `subagents/agent-acompact-*.jsonl`, and
    /// 13,121,983 under `observer-sessions` (a 6.5 MB `queue-operation`
    /// followed by a 6.5 MB user record). Only the population filter
    /// separates those from the openable set, and the cliff is silent — the
    /// row degrades to "Untitled" *and* escapes the `sdk-*` filter.
    ///
    /// Non-private so the sidebar logic probe can build a fixture that
    /// exceeds it rather than hardcoding a copy that could drift.
    static let metadataMaxScanSize = 2_097_152

    /// Read the header records of a JSONL and pull out everything the sidebar
    /// needs from them. Returns the cwd too so session discovery can skip
    /// decoding the folder name. Also scans up to the last 32KB — whatever of
    /// it the line scan did not already cover — for `type: "relocated"`
    /// events, so a session moved into a git worktree mid-way resolves to its
    /// current cwd, not the launch cwd.
    ///
    /// `isAutomated` flags non-interactive `claude -p` / SDK-driven runs
    /// (memory observers, sub-agents from `/ship-it`, plugin background
    /// reviews, etc.), detected via the `entrypoint: "sdk-*"` marker
    /// (`sdk-cli`, `sdk-py`, `sdk-ts`). It rides the session's HEADER records
    /// generally — `user`, `attachment`, `system` and `progress` all carry it,
    /// not only the user line as this said before — which is why
    /// `HeaderScanner.consume` reads it above the `guard let type`.
    ///
    /// It does NOT usually arrive early enough to spare the SSH remote path an
    /// escalation. Measured 2026-09-08 over the AUTOMATED transcripts the
    /// loaders can open (`entrypoint: "sdk-*"`, n≈890), the first
    /// entrypoint-bearing record is a `user` record 857 times against 24
    /// `attachment` and 7 `progress`. Automated is the population that matters
    /// here, and naming it is the point: over ALL openable transcripts
    /// `attachment` leads 29.5% of the time, so the same question answered on
    /// the wrong set flips the conclusion. An earlier version of this called
    /// it "often" and did not say which set it counted; 2.7% is not often, and
    /// the escalation carries the weight.
    ///
    /// The per-line classification itself lives in `HeaderScanner`, shared
    /// verbatim with `RemoteSessionHistory`, which runs it over header bytes
    /// fetched from another machine.
    ///
    /// **Scanning is by whole line, never by byte prefix, and the byte budget
    /// is a floor rather than a hard stop.** A JSONL record is only usable
    /// when the entire line is present, and the CLI writes single records far
    /// larger than any fixed window: a `/security-review` run opens with a
    /// ~90KB `queue-operation` holding the whole diff, and its `type: "user"`
    /// record — the one carrying `entrypoint`, `cwd` and the prompt — starts
    /// at byte 91,815 and runs 92,028 bytes. A flat 128KB read therefore ended
    /// *inside* that record, `JSONSerialization` rejected the fragment, and
    /// the file looked like it had no user line at all: no `entrypoint` (so
    /// the `sdk-*` filter never fired) and no title. Several such rows sat in
    /// the sidebar as "Untitled" — two symptoms, one cause.
    ///
    /// The scan escalates — one chunk at a time, to `metadataMaxScanSize` —
    /// only while it has *not yet parsed a single* `type: "user"` record.
    /// That is the signal that the window never reached the header, rather
    /// than that the header was uninteresting; a session whose first user
    /// record carries no text still ends the escalation, which is a real hole
    /// and not one worth widening the gate for (measured: 0 of 1,047 local
    /// sessions have a text-less first user record; the probe pins the hole so
    /// widening it can't happen by accident). A file that blows the ceiling
    /// keeps whatever it parsed below it, which for a single over-ceiling
    /// leading record means no entrypoint and "Untitled".
    ///
    /// **Per-file line-scan cost is unchanged for a session that does not
    /// escalate, but the refresh cost is not, because the escalating sessions
    /// cluster in the recent window the loader actually reads.** (The tail
    /// window can start earlier than it used to, costing up to 32KB more on a
    /// file that stops mid-record; corpus-wide the tail read shrinks, because
    /// escalated files start theirs later.) Over the openable population
    /// (see `metadataMaxScanSize`) 31 of 1,047 escalate, and the whole-corpus
    /// read moves 105,103,370 → 112,112,155 bytes; over the newest 50 FILES —
    /// the window `loadAllSessions` read at the time — 15 escalate and it
    /// moves 5,536,876 → 7,365,828, because a day spent running
    /// `/security-review` fills that window with exactly the sessions that
    /// need escalating. That window is wider now, and disproportionately so
    /// for this cost: it reads until `maxSessionsToKeep` rows survive, and
    /// the files it therefore reads on top are the automated ones, which are
    /// the escalating ones. **The uncapped path is also the main-thread
    /// one**: `loadAllSessions`'s two callers both `Task.detached` and it
    /// caps its scan at `maxSessionsToScan`, while `loadSessionsFromDir` is
    /// reached synchronously from `LauncherView.latestSession(for:)` — a
    /// SwiftUI `View`, so main-actor — over every JSONL in one project folder.
    /// Measured worst *project* folder here: 159 files, 16.6 → 17.8 MiB. The
    /// skip list lives on `loadAllSessions`, not here, so the worst folder
    /// this path could be handed is `observer-sessions` itself at 1,056 files,
    /// 111.9 → 1,045.2 MiB — which is the argument for keeping that list on
    /// the caller rather than moving it down.
    private static func extractMetadata(fromPath path: String) -> (title: String, cwd: String?, isBackgroundScheduled: Bool, isAutomated: Bool, startedAt: Date?, firstPrompt: String?) {
        extractMetadataIfReadable(fromPath: path) ?? unreadableMetadata
    }

    private static let unreadableMetadata: Metadata = ("Untitled", nil, false, false, nil, nil)

    private static func extractMetadataIfReadable(fromPath path: String) -> Metadata? {
        guard var metadata = boundedMetadataIfReadable(fromPath: path) else { return nil }
        // Not for rows every caller drops: this can read the whole transcript, once.
        if !metadata.isBackgroundScheduled, !metadata.isAutomated,
           let moved = relocationPastTail(jsonlPath: path, boundedCwd: metadata.cwd) {
            metadata.cwd = moved
        }
        return metadata
    }

    /// True when `folder` — a transcript's storage folder name — is an encoding of `directory`, by either spelling.
    static func isTranscriptFolder(_ folder: String, of directory: String) -> Bool {
        encodedFolderCandidates(for: directory).contains(folder)
            || encodedFolderCandidates(for: URL(fileURLWithPath: directory).resolvingSymlinksInPath().path).contains(folder)
    }

    /// The folder a session moved to when the bounded read missed its `relocated` record, or nil.
    /// The CLI files a transcript under the folder the session is in, so a bounded cwd the transcript
    /// is NOT filed under means the record has scrolled out of the tail: read the last one from the
    /// whole transcript, and believe it only if the transcript is filed under it.
    static func relocationPastTail(
        jsonlPath: String,
        boundedCwd: String?,
        scan: (String) -> String? = { RelocationScans.shared.lastRelocatedCwd(atPath: $0) }
    ) -> String? {
        let folder = URL(fileURLWithPath: jsonlPath).deletingLastPathComponent().lastPathComponent
        if let boundedCwd, isTranscriptFolder(folder, of: boundedCwd) { return nil }
        guard let moved = scan(jsonlPath), isTranscriptFolder(folder, of: moved) else { return nil }
        return moved
    }

    /// How far each transcript has been read for `relocated` records and the last one seen, so a
    /// repeated lookup reads only what was appended. Locked around the table only, never the read:
    /// the session loaders run off-main while the launcher asks from the main actor.
    final class RelocationScans: @unchecked Sendable {
        static let shared = RelocationScans()
        private let lock = NSLock()
        private var scans: [String: (end: UInt64, cwd: String?)] = [:]

        func lastRelocatedCwd(atPath path: String) -> String? {
            let stored: (end: UInt64, cwd: String?)? = lock.withLock { scans[path] }
            let kept = stored ?? (end: 0, cwd: nil)
            let scan = ClaudeSessionHistory.lastRelocatedCwd(atPath: path, from: kept.end)
            // A lower end means the file was replaced: what the old one said no longer holds.
            let cwd = scan.cwd ?? (scan.end < kept.end ? nil : kept.cwd)
            lock.withLock { scans[path] = (scan.end, cwd) }
            return cwd
        }
    }

    private static func boundedMetadataIfReadable(fromPath path: String) -> Metadata? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        var scanner = HeaderScanner()

        var carry = Data()
        var scannedBytes = 0
        var atEOF = false

        while !scanner.stopScan, !atEOF, scannedBytes < metadataMaxScanSize {
            // Past the head chunk, keep going only while the header is still
            // out of reach — except that a non-empty `carry` may be a
            // COMPLETE final record rather than a fragment. Which one it is
            // depends solely on whether the file ends here, so ask, with a
            // single byte, instead of guessing. Without this a file whose
            // size is an exact multiple of the chunk loses its last record.
            if scannedBytes >= metadataHeadSize, scanner.sawUserRecord {
                if !carry.isEmpty { atEOF = handle.readData(ofLength: 1).isEmpty }
                break
            }

            let want = min(metadataHeadSize, metadataMaxScanSize - scannedBytes)
            let chunk = handle.readData(ofLength: want)
            scannedBytes += chunk.count
            // Only a zero-length read proves EOF. A short read implies it on a
            // local regular file and not necessarily anywhere else, so reading
            // one more time costs a syscall and removes an assumption.
            if chunk.isEmpty {
                atEOF = true
                break
            }
            carry.append(chunk)

            var searchStart = carry.startIndex
            while let newline = carry[searchStart...].firstIndex(of: 0x0A) {
                scanner.consume(Data(carry[searchStart..<newline]))
                searchStart = newline + 1
                if scanner.stopScan { break }
            }
            // Keep only the unterminated tail; the copy re-bases the indices.
            carry = Data(carry[searchStart...])
        }

        // A final record with no trailing newline is complete only at EOF.
        // Hitting the ceiling instead leaves a fragment, which is exactly what
        // must not be parsed.
        // `consume` silently rejects a line it cannot parse, so `carry` is NOT
        // cleared here even on success. These files are appended to by running
        // sessions, so "EOF" can mean "the CLI has not finished this record
        // yet" — clearing would fold an unparsed fragment into `consumedBytes`
        // below and hand the tail scan a mid-record start, which is the exact
        // hole that bound exists to close. Leaving it costs the tail scan one
        // re-read: for a record `consume` accepted that is exactly idempotent,
        // and relocation is last-wins. For one it REJECTED it is not — the
        // tail decodes lossily, so a `relocated` carrying a byte that is
        // invalid on disk can be accepted there after being refused here.
        // Measured, and left as is: `resolveProjectPath` checks the directory
        // exists before using it.
        if !scanner.stopScan, atEOF, !carry.isEmpty {
            scanner.consume(carry)
        }

        // Bytes consumed as WHOLE LINES — which is not the same as bytes read,
        // and the tail window below has to be bounded by this one. The line
        // scan almost always stops mid-record, and that record's leading bytes
        // are inside the read region while its tail is not; bounding the tail
        // at `scannedBytes` would start it mid-record, the boundary probe would
        // correctly call the remainder a fragment, and neither half would ever
        // look at it. A `relocated` event landing there would be lost — and it
        // is the tail scan's whole job not to lose one. Bounding here instead
        // starts the tail exactly on a line boundary. That also recovers a
        // record straddling the head chunk — but only while the file ends
        // within 32KB of it; past that `fileSize - tailSize` dominates and the
        // straddling record falls in the gap neither half reads, exactly as it
        // did before. The probe pins the naive bytes-read alternative, not the
        // pre-PR constant, which this fixture's size happens to survive.
        let consumedBytes = UInt64(scannedBytes - carry.count)

        // Sessions can be `relocated` many MB into the JSONL (e.g. a long
        // LSE-Core session that later cd into `.claude/worktrees/…`). The
        // head chunk misses that; the CLI still stores the JSONL under the
        // current encoded cwd, so returning the stale launch cwd here would
        // make `--resume` spawn the CLI in the wrong dir → CLI can't find
        // the JSONL → empty session with a fresh id (see `backfillResumeId`
        // in logs). Scan the tail for the latest relocation event.
        // On I/O failure we keep head-only data; `loadAllSessions`'s
        // encoded-folder verification still protects against a stale cwd.
        if !scanner.isBackgroundScheduled {
            var stage = "seekToEnd"
            do {
                let fileSize = try handle.seekToEnd()
                if fileSize > consumedBytes {
                    let tailSize: UInt64 = 32_768
                    let tailStart = max(consumedBytes, fileSize - min(tailSize, fileSize))
                    // Only drop the first tail line when `tailStart` lands
                    // mid-line. If the previous byte is `\n`, the first line
                    // is complete — dropping it would lose a `relocated`
                    // event that begins exactly at the window boundary.
                    // Offset 0 is a line start by definition and has no
                    // previous byte to probe. Reached whenever the scan
                    // consumed no whole line — any file with no newline in the
                    // region it read — and the file fits in one tail window.
                    // The probe's own `arrayContentJSONL` is that shape, so
                    // this runs on every CI build. Three reviewers have now
                    // reasoned about this branch and the first two deleted it
                    // in their heads; measure before believing either.
                    var startsAtLineBoundary = tailStart == 0
                    if tailStart > 0 {
                        stage = "seek to tailStart-1"
                        try handle.seek(toOffset: tailStart - 1)
                        stage = "read boundary byte"
                        if let probe = try handle.read(upToCount: 1), probe == Data([0x0A]) {
                            startsAtLineBoundary = true
                        }
                    }
                    stage = "seek to tailStart"
                    try handle.seek(toOffset: tailStart)
                    stage = "readToEnd"
                    let tailData = try handle.readToEnd() ?? Data()
                    let tailText = String(decoding: tailData, as: UTF8.self)
                    let tailLines = tailText.split(separator: "\n", omittingEmptySubsequences: true)
                    let start = startsAtLineBoundary ? 0 : 1
                    if start < tailLines.count {
                        // Reversed: the last relocated in the tail wins on first hit.
                        for line in tailLines[start...].reversed() {
                            guard line.contains("relocated"),
                                  let lineData = line.data(using: .utf8),
                                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                                  json["type"] as? String == "relocated",
                                  let value = json["relocatedCwd"] as? String, !value.isEmpty
                            else { continue }
                            scanner.noteRelocated(value)
                            break
                        }
                    }
                }
            } catch {
                logger.error("extractMetadata: tail scan I/O failed at \(stage, privacy: .public) for \(path, privacy: .private): \(String(describing: error), privacy: .public)")
            }
        }

        return scanner.result
    }
}

extension ClaudeSessionHistory {
    /// A transcript record's `timestamp` (ISO 8601 with milliseconds, as the CLI writes it).
    static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    /// The per-line half of `extractMetadata`, lifted out of it so the SSH
    /// remote path can apply the SAME filters to header bytes fetched off
    /// another machine.
    ///
    /// The alternative was reimplementing the `entrypoint: "sdk-*"` and
    /// `<scheduled-task` tests in the remote shell, which puts two copies of
    /// the filter one network hop apart where nothing can notice them
    /// drifting — and the drift is silent: a stale copy resumes an automated
    /// run instead of the user's session. Measured on the remote host this
    /// was built against, the third-newest JSONL in a real project folder was
    /// exactly such a run (a `/security-review`, `entrypoint: "sdk-py"`).
    ///
    /// Line-oriented only: `extractMetadata` keeps the escalation loop and the
    /// tail relocation scan, both of which need a seekable handle.
    ///
    /// The two are NOT alike in whether the remote path can do without them,
    /// and the first revision of this comment said it could do without both.
    /// The relocation scan it genuinely does not need — the user picked the
    /// directory, so there is no relocated cwd to resolve. Escalation it does:
    /// `isAutomated == false` means "no `sdk-*` entrypoint was SEEN", which is
    /// only "not automated" once the header was actually reached, and
    /// `sawUserRecord` is this type's own evidence for that. A reviewer sampled
    /// the newest 50 files on this machine and found one automated transcript
    /// yielding no entrypoint inside a single head chunk, so
    /// `RemoteSessionHistory` escalates its window on that signal rather than
    /// reading one fixed chunk. That sample is its own and was taken days
    /// after `maxSessionsToKeep`'s; the automated share of a "newest 50" drifts
    /// as the machine is used, so the two are not reconcilable and neither is
    /// restated as the other's.
    struct HeaderScanner {
        private var firstUserMessage: String?
        private var firstCwd: String?
        /// The first timestamped record's `timestamp`: when the session started.
        private var startedAt: Date?
        /// The first prompt a person typed within the header window, longer than the title's cut.
        /// Meta records (hook output, command caveats) and tool results are not prompts.
        private var firstPrompt: String?
        static let firstPromptMaxLength = 500
        private var lastRelocatedCwd: String?
        private var entrypoint: String?
        private(set) var isBackgroundScheduled = false
        private(set) var sawUserRecord = false
        /// True once ANY line parsed as JSON. Separates "the window ended
        /// before the header" from "these bytes are not a transcript" — one is
        /// worth reading further for, the other is worth rejecting, and the
        /// SSH remote path accepted both as a session until a reviewer split
        /// them. Local callers do not read it: `extractMetadata` returns
        /// whatever it parsed either way.
        private(set) var sawAnyRecord = false
        /// Set by the one record whose CONTENT ends the scan - see `consume`.
        private(set) var stopScan = false

        /// Whole lines only, so JSON is parsed straight from the line's bytes.
        /// The old lossy String decode existed to survive a window boundary
        /// landing inside a multibyte sequence; complete lines can't have one.
        /// It also repaired bytes that were invalid *on disk*, which this does
        /// not — such a line is now rejected outright. That is the better
        /// failure (a mangled title is worse than none) but it is a real
        /// behaviour change, and on a header line it costs the title and the
        /// `sdk-*` filter together — the pair `extractMetadata`'s escalation
        /// exists to recover ("two symptoms, one cause" on its own doc).
        mutating func consume(_ lineData: Data) {
            guard !lineData.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { return }
            sawAnyRecord = true

            if firstCwd == nil, let value = json["cwd"] as? String, !value.isEmpty {
                firstCwd = value
            }

            if startedAt == nil, let value = json["timestamp"] as? String {
                startedAt = ClaudeSessionHistory.parseTimestamp(value)
            }

            if entrypoint == nil, let value = json["entrypoint"] as? String, !value.isEmpty {
                entrypoint = value
            }

            guard let type = json["type"] as? String else { return }

            // `type: "relocated"` is the CLI's own signal that the session
            // moved to a new project folder (typically a git worktree). The
            // JSONL is stored under the encoded *relocated* cwd, so this
            // must beat the stale launch cwd captured above. Later entries
            // override earlier ones.
            if type == "relocated",
               let value = json["relocatedCwd"] as? String, !value.isEmpty
            {
                lastRelocatedCwd = value
            }

            if !isBackgroundScheduled,
               type == "queue-operation",
               json["operation"] as? String == "enqueue",
               let content = json["content"] as? String,
               content.contains("<scheduled-task")
            {
                isBackgroundScheduled = true
                // The only record whose *content* ends the scan. Do not add
                // cwd or title to that list — a scheduled-task enqueue can
                // appear after the first user line in some JSONL orderings,
                // so stopping on those would step over it. (The byte loop has
                // its own exit once a `user` record has parsed AND the head
                // chunk is behind it; that one is about the window, not about
                // what was found.)
                stopScan = true
            }

            // `ai-title` is not read: it is generated inside the session, so it
            // carries the user's persona (20 of 38 in the week of 2026-11-16).

            guard type == "user" else { return }
            sawUserRecord = true

            if firstUserMessage == nil, let message = json["message"] as? [String: Any] {
                if let content = message["content"] as? String, !content.isEmpty {
                    firstUserMessage = String(content.prefix(100))
                } else if let contentArr = message["content"] as? [[String: Any]] {
                    let joined = contentArr.compactMap { $0["text"] as? String }.joined(separator: " ")
                    if !joined.isEmpty { firstUserMessage = String(joined.prefix(100)) }
                }
            }

            if firstPrompt == nil, json["isMeta"] as? Bool != true, json["isCompactSummary"] as? Bool != true,
               let message = json["message"] as? [String: Any] {
                let texts: [String]
                if let content = message["content"] as? String {
                    texts = [content]
                } else if let blocks = message["content"] as? [[String: Any]] {
                    // A tool result is a user record too; only text blocks are what someone typed.
                    texts = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
                } else {
                    texts = []
                }
                // Per block, by the prompt history's rule (`classifyUserRecord`: keep-alive, caveats,
                // CLI markup), plus any other leading tag (`<ide_opened_file>`): those blocks can
                // precede the person's text in the same record.
                let typed = texts.compactMap { text -> String? in
                    let block: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
                    guard case .prompt(let trimmed) = ClaudeSessionHistory.classifyUserRecord(block),
                          !trimmed.hasPrefix("<") else { return nil }
                    return trimmed
                }.joined(separator: " ")
                if !typed.isEmpty {
                    firstPrompt = String(typed.prefix(Self.firstPromptMaxLength))
                }
            }
        }

        /// Record a relocation the line scan never reached. Only
        /// `extractMetadata`'s tail scan calls this; last write wins, which is
        /// the line scan's own rule.
        mutating func noteRelocated(_ cwd: String) { lastRelocatedCwd = cwd }

        var result: (title: String, cwd: String?, isBackgroundScheduled: Bool, isAutomated: Bool, startedAt: Date?, firstPrompt: String?) {
            (firstPrompt.map { String($0.prefix(100)) } ?? firstUserMessage ?? "Untitled",
             lastRelocatedCwd ?? firstCwd,
             isBackgroundScheduled,
             entrypoint?.hasPrefix("sdk-") == true,
             startedAt,
             firstPrompt)
        }
    }
}
