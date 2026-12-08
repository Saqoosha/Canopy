import Foundation
import os.log

enum GitWorktree {
    private static let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "GitWorktree")

    /// All Canopy-created worktrees live here, grouped by repository name —
    /// hidden away from the projects tree so the repo's parent folder stays
    /// clean (same shape as Cursor's ~/.cursor/worktrees).
    static let worktreesRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/worktrees", isDirectory: true)

    /// Display label for a session directory. Recognized worktree layouts
    /// (managed root, `<repo>-worktrees` sibling, and in-repo
    /// `<repo>/.claude/worktrees/<branch>`) surface the repository the
    /// worktree belongs to ("Canopy · fix-foo").
    ///
    /// **`branch` is the VCS's own answer and wins when present**, except on
    /// No folder, and passing it is what makes this function stop guessing. Without it the
    /// second component is the worktree FOLDER name, which only *usually*
    /// equals the branch: `git worktree add -b feature/foo` flattens the `/`
    /// to `-` in the directory name, a later `git switch` inside the worktree
    /// moves the branch while the folder name is frozen, and a checkout that
    /// is not one of the three recognized layouts produces no branch guess at
    /// all. Those cases are why a live session should pass its
    /// `StatusBarData.gitBranch`; a closed row has no process to ask, so it
    /// keeps the guess rather than showing nothing.
    ///
    /// Worktrees outside the recognized layouts fall back to the plain folder
    /// name by design.
    static func projectDisplayName(for dir: URL, branch: String? = nil) -> String {
        if NoFolder.isNoFolder(dir) { return NoFolder.displayName }
        if let branch {
            let name = branchNameOnly(branch)
            if !name.isEmpty { return "\(repoName(for: dir)) · \(name)" }
        }
        if let parts = worktreeParts(for: dir) {
            return "\(parts.repo) · \(parts.branch)"
        }
        return dir.standardizedFileURL.lastPathComponent
    }

    /// Strip the working-copy status `ShimProcess.detectVCSInfo` appends on the
    /// jj path, where the value it reports is `"<bookmark> (empty)"` or
    /// `"<bookmark> (modified)"`. That suffix belongs on the status bar's pill,
    /// which already shows it — carried into a row subtitle it reads as part of
    /// the branch name, duplicates what is on screen a few points below, and
    /// changes as the user edits, so the label would flicker between two
    /// spellings of the same branch. Measured on this repo, which is
    /// jj-colocated: the subtitle rendered `Canopy · main (modified)`.
    ///
    /// Only the two literals that function can produce are stripped, and only
    /// as a suffix, so a git branch that genuinely contains parentheses is left
    /// alone. A jj working copy with no bookmark reports a change id instead;
    /// that is kept, since it still names the change the pane is on.
    static func branchNameOnly(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        for suffix in [" (empty)", " (modified)"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// The repository a directory belongs to, with no branch component: the
    /// owning repo for a recognized worktree layout, else the folder's own
    /// name, or No folder's label. Path shape alone settles every folder but
    /// another one named like No folder's, so it stays cheap enough for a per-row render.
    static func repoName(for dir: URL) -> String {
        if NoFolder.isNoFolder(dir) { return NoFolder.displayName }
        return worktreeParts(for: dir)?.repo ?? dir.standardizedFileURL.lastPathComponent
    }

    /// True when `dir` is a Canopy-recognized worktree — the managed root
    /// (`~/.claude/worktrees/<repo>/<branch>`), the sibling
    /// `<repo>-worktrees/<branch>` layout, or the in-repo
    /// `<repo>/.claude/worktrees/<branch>` layout. Path shape only; no
    /// filesystem check.
    static func isManagedWorktree(_ dir: URL) -> Bool {
        worktreeParts(for: dir) != nil
    }

    // Purely lexical: standardizes the URL ("..", ".") then string-matches
    // the three known worktree layouts. Symlink resolution is skipped so this
    // stays cheap enough to call per sidebar-row render; false negatives are
    // acceptable at both call sites (a display label falls back to the plain
    // folder name; a worktree that briefly evades the Recents filter is
    // harmless).
    private static func worktreeParts(for dir: URL) -> (repo: String, branch: String)? {
        let standardized = dir.standardizedFileURL
        let name = standardized.lastPathComponent
        let parent = standardized.deletingLastPathComponent()
        // Managed layout: ~/.claude/worktrees/<repo>/<branch>
        if parent.deletingLastPathComponent().path == worktreesRoot.path {
            return (parent.lastPathComponent, name)
        }
        // Sibling layout (<repoParent>/<repo>-worktrees/<branch>): used by
        // pre-release Canopy builds and common external tooling conventions.
        let parentName = parent.lastPathComponent
        let suffix = "-worktrees"
        if parentName.hasSuffix(suffix), parentName.count > suffix.count {
            return (String(parentName.dropLast(suffix.count)), name)
        }
        // In-repo layout (<repo>/.claude/worktrees/<branch>): observed in
        // practice for repos that keep worktrees under their own
        // .claude/worktrees/ dir; path shape only, no filesystem check.
        if parentName == "worktrees",
           parent.deletingLastPathComponent().lastPathComponent == ".claude"
        {
            let repoRoot = parent.deletingLastPathComponent().deletingLastPathComponent()
            let repoName = repoRoot.lastPathComponent
            // Reject when `.claude` is at the filesystem root (`/.claude/…`):
            // there is no real repo name to surface, and `lastPathComponent`
            // on `/` returns `/`.
            // Also reject when this IS the managed root itself
            // (`~/.claude/worktrees/<branch>` — one level under worktreesRoot):
            // that path shape matches in-repo layout lexically but would
            // falsely attribute the home-dir basename as the "repo".
            if !repoName.isEmpty, repoName != "/", repoRoot.path != "/",
               parent.path != worktreesRoot.path
            {
                return (repoName, name)
            }
        }
        return nil
    }

    /// A main checkout holds its `.git` as a folder; a linked worktree's is a file.
    static func isMainCheckout(_ dir: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path,
                                              isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The main checkout a removed worktree hung off, where its sessions can be
    /// reopened. Git no longer knows the worktree, so the path has to say: the
    /// in-repo and sibling layouts name the checkout outright, and the managed
    /// one (`~/.claude/worktrees/<repo>/<branch>`) names only the repository, so
    /// a known checkout of that name stands in — when exactly one resolves.
    static func checkoutForRemovedWorktree(
        _ dir: URL, knownCheckouts: [URL],
        isCheckout: (URL) -> Bool = { isMainCheckout($0) },
        realPath: (URL) -> String = { realPath(of: $0) },
        recordedOrigin: (URL) -> String? = { recordedOrigin(of: $0) }
    ) -> URL? {
        // A recorded origin wins over any namesake; a repository with no checkout has none to reopen in.
        if let recorded = recordedOrigin(dir) {
            if recorded.isEmpty { return nil }
            let checkout = URL(fileURLWithPath: recorded)
            if isCheckout(checkout) { return URL(fileURLWithPath: realPath(checkout)) }
            // Moved or re-cloned: fall back to the name, as before origins were recorded.
            logger.notice("rescue: recorded checkout \(recorded, privacy: .private) of \(dir.path, privacy: .private) is no longer a checkout")
        }
        let standardized = dir.standardizedFileURL
        let parent = standardized.deletingLastPathComponent()
        let parentName = parent.lastPathComponent
        let candidates: [URL]
        if parent.deletingLastPathComponent().path == worktreesRoot.path {
            let repo = parentName
            candidates = knownCheckouts.filter {
                $0.standardizedFileURL.lastPathComponent == repo
                    || URL(fileURLWithPath: realPath($0)).lastPathComponent == repo
            }
        } else if parentName.hasSuffix("-worktrees"), parentName.count > "-worktrees".count {
            candidates = [parent.deletingLastPathComponent()
                .appendingPathComponent(String(parentName.dropLast("-worktrees".count)))]
        } else if parentName == "worktrees", parent.deletingLastPathComponent().lastPathComponent == ".claude",
                  parent.path != worktreesRoot.path {
            candidates = [parent.deletingLastPathComponent().deletingLastPathComponent()]
        } else {
            return nil
        }
        // The real path, which is how the CLI records a cwd and names its project folder.
        let real = Set(candidates.filter(isCheckout).map(realPath))
        return real.count == 1 ? real.first.map { URL(fileURLWithPath: $0) } : nil
    }

    /// `realpath(3)`: unlike `resolvingSymlinksInPath`, keeps `/private/tmp` as the CLI records it.
    static func realPath(of url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func isGitRepo(_ dir: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let gitPath = dir.appendingPathComponent(".git").path
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory) else {
            return false
        }
        return true
    }

    static func sanitizeBranchName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: " ", with: "-")

        let invalidScalars = CharacterSet(charactersIn: "~^:?*[]\\").union(.whitespacesAndNewlines)
        s = String(s.unicodeScalars.filter { !invalidScalars.contains($0) })

        while s.contains("//") {
            s = s.replacingOccurrences(of: "//", with: "/")
        }

        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/."))

        if s.hasSuffix(".lock") {
            s = String(s.dropLast(".lock".count))
        }

        return s
    }

    /// Longest branch name accepted from either naming route.
    ///
    /// Not a git limit — git takes far longer. It is a display limit: the name
    /// becomes the worktree's folder name, and the folder name is the second
    /// half of every `Canopy · <branch>` subtitle in the sidebar.
    static let maxBranchNameLength = 40

    /// A branch name derived from the user's first prompt with no model call.
    ///
    /// The fallback under `WorktreeBranchNamer`, not a competitor to it: a
    /// model reads intent ("fix the CI assertion counts" → `ci-assert-counts`)
    /// where this only strips and joins. It exists because the alternative
    /// fallback is `suggestedBranchName`'s timestamp, and timestamps are
    /// measured to be the useless case — of the two worktrees Canopy's own
    /// launcher has ever created on this machine, both were named that way and
    /// neither was used again.
    ///
    /// Returns "" for a prompt with no ASCII word characters at all, which
    /// includes every all-Japanese prompt. That is deliberate: a branch named
    /// from nothing is worse than a timestamp, so the caller falls through.
    static func slugFromPrompt(_ prompt: String, maxLength: Int = maxBranchNameLength) -> String {
        let lowered = prompt.lowercased()
        var words: [String] = []
        var current = ""
        for scalar in lowered.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }

        // Dropped before assembly, not after: leading filler ("please fix the
        // …") would otherwise eat the length budget and leave the name
        // describing nothing.
        let filler: Set<String> = [
            "a", "an", "the", "please", "can", "you", "could", "would", "i", "we",
            "to", "of", "in", "on", "for", "and", "or", "is", "are", "be", "it",
            "this", "that", "my", "our", "let", "s", "lets", "just", "want",
        ]
        var kept = words.filter { !filler.contains($0) }
        if kept.isEmpty { kept = words }

        var slug = ""
        for word in kept {
            let candidate = slug.isEmpty ? word : slug + "-" + word
            if candidate.count > maxLength { break }
            slug = candidate
        }
        // One word longer than the whole budget yields "" above, which would
        // fall through to a timestamp for a prompt that plainly has content.
        if slug.isEmpty, let first = kept.first {
            slug = String(first.prefix(maxLength))
        }
        return slug
    }

    static func suggestedBranchName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "work-\(formatter.string(from: now))"
    }

    /// Set when the watchdog terminated the process, so the error path can
    /// distinguish a timeout from a normal git failure.
    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func set() { lock.lock(); fired = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return fired }
    }

    /// What a finished subprocess left behind.
    struct CommandResult {
        var status: Int32
        var stdout: Data
        var stderr: String
    }

    /// Run one short-lived tool under a watchdog.
    ///
    /// Shared by every subprocess this file spawns rather than written out per
    /// call site, because the hazard is identical at each and is not obvious:
    /// `git` blocks forever on a git-lfs credential prompt, an askpass, or a
    /// stuck hook, and hangs the launcher with no error and nothing in the log.
    /// (Seeding used to run `/bin/cp` through here too — the measured note
    /// below is from that era — and now calls `clonefile(2)` directly.)
    ///
    /// `wantsStdout` is a parameter rather than always-on. Draining two pipes
    /// in sequence deadlocks the moment the one NOT being read fills its 64KB
    /// buffer: the child blocks writing to it, so the stream being read never
    /// reaches EOF. A caller that needs only a status takes the single-stream
    /// path, which cannot deadlock; callers that need stdout pay for a
    /// concurrent drain (same reason `CloneRepoSheet` uses a group).
    /// The two drains' output, written off the calling thread.
    ///
    /// Plain `var`s captured by those closures compile with "mutation of
    /// captured var in concurrently-executing code", and a warning left
    /// standing next to correct code reads as a defect to the next person.
    /// The synchronisation is real and is what `@unchecked` asserts: the two
    /// writers touch different fields and never race each other, `group.wait()`
    /// orders both before the `signal()`, and the caller reads only after its
    /// `wait()` returns. On the wedge path the caller throws without reading,
    /// so a writer still parked in `readDataToEndOfFile` has nothing to race.
    private final class OutputBox: @unchecked Sendable {
        var out = Data()
        var err = Data()
    }

    /// The process environment with Homebrew's bin directories appended to PATH.
    /// Canopy and canopyd run with PATH=/usr/bin:/bin:/usr/sbin:/sbin, so git could
    /// not start Homebrew's `git-lfs filter-process`, and checking out an LFS repo
    /// failed (`worktree add` on studio, 2026-12-08).
    static func environmentWithHomebrewPath() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let currentPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let existing = Set(currentPath.split(separator: ":").map(String.init))
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin"].filter { !existing.contains($0) }
        if !extraPaths.isEmpty { env["PATH"] = ([currentPath] + extraPaths).joined(separator: ":") }
        return env
    }

    private static func runCommand(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        wantsStdout: Bool = false
    ) throws -> CommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let stdoutPipe = wantsStdout ? Pipe() : nil
        proc.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        // Inherited stdin is what makes the LFS half of the hint below
        // reachable at all: a git credential prompt reads from it, and
        // inheriting Canopy's parks that read on a terminal nobody is watching
        // until the watchdog fires. `/dev/null` turns the hang into an
        // immediate failure carrying git's own message on stderr. Nothing run
        // through here reads stdin.
        proc.standardInput = FileHandle.nullDevice
        proc.environment = environmentWithHomebrewPath()

        let timedOut = TimeoutFlag()
        let reaped = TimeoutFlag()
        // A/B on the probe, 2026-12-08: topLevel timed out 2/2 at .utility, 0/2 here; why is not known.
        let queue = DispatchQueue.global(qos: .userInitiated)
        let watchdog = DispatchWorkItem { [weak proc] in
            guard let proc, !reaped.value, proc.isRunning else { return }
            timedOut.set()
            proc.terminate()
        }
        // Escalation, not decoration, and `reaped` NARROWS the check-then-act
        // window rather than closing it. Both points are argued once, on
        // `CLIOneShot.killGrace`, whose constant this reuses rather than
        // re-types — a number copied here is one that can drift from the
        // reasoning that justifies it. That doc still names `waitUntilExit()`;
        // the reasoning transfers to `exited`, the primitive does not.
        let killer = DispatchWorkItem { [weak proc] in
            guard let proc, !reaped.value, proc.isRunning else { return }
            kill(proc.processIdentifier, SIGKILL)
        }
        queue.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        queue.asyncAfter(deadline: .now() + timeout + CLIOneShot.killGrace, execute: killer)

        // The child's exit is observed through `terminationHandler` rather
        // than `waitUntilExit()`. Scope that to THIS function: it was the only
        // call site that ran `run()` on one thread and waited on another. Every
        // other `waitUntilExit()` in `Sources/` — thirteen of them, `CLIOneShot`
        // and the probe's own `git init` included, and read rather than assumed
        // — does both on one and the same thread, so none of them has that
        // split, and they are left alone rather than swept.
        //
        // MEASURED 2026-09-10, seeding a worktree of `Canopy-Mobile`: the first
        // `/bin/cp` — an 11-file, 48 KB `.xcodeproj` — had exited, had been
        // reaped (no zombie under the app) and had copied every one of its
        // files, its single pipe was at EOF (`wantsStdout: false`, so there is
        // only stderr), and the worker was still parked in `mach_msg` inside
        // `waitUntilExit()` when the caller's bound expired 308 s later (300
        // plus the two slacks in force then). A clone that had copied
        // everything was reported `failed`, and the launcher showed "Copying
        // Build Files…" over it for five minutes.
        //
        // "Reaped" is the load-bearing word, and the step after it is inference
        // rather than observation: a reaped child means Foundation's exit
        // monitor had already run, and on Darwin that monitor is what invokes
        // `terminationHandler` — so the handler would have fired for this exact
        // failure. Nobody watched it fire; no handler was installed at the time.
        //
        // The MECHANISM is not established, and two measurements bracket it
        // rather than settle it. A healthy `waitUntilExit()` polls the CALLING
        // thread's runloop — documented in `NSTask.h`, and measured at ~15 Hz
        // even on a `DispatchQueue.global` worker, so one dropped wakeup would
        // heal itself in milliseconds — yet the failing thread was parked in
        // `mach_msg` for essentially every sample of a 3 s `sample(1)` run.
        // Whatever this was, it was not a single missed wakeup on an otherwise
        // spinning poll, and "no runloop was running" does not describe it
        // either. 1,600 runs of a STANDALONE reproduction never reproduced it,
        // which may mean the race is rare or may mean the harness lacked
        // whatever the app supplies. Dropping the dependency is what that state
        // of knowledge supports; shortening the bound is not.
        //
        // What the swap gives up, since nothing else records it: that poll
        // re-checks `isRunning`, so it can recover on its own, where a
        // `terminationHandler` is one-shot and a lost delivery parks the worker
        // for good. The caller is bounded either way by `done.wait(timeout:)`.
        //
        // `terminationHandler`'s execution context is undefined per `NSTask.h`
        // (measured once on a shared global root queue), and that is fine:
        // signalling a semaphore is valid from any context, which is the real
        // reason this works. Assigning before `run()` is hygiene, not a
        // guarantee being leaned on: the same header says a handler set after
        // the child has finished runs anyway (and it does, 100/100), and an
        // exit landing before `exited.wait()` is covered by the semaphore.
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }

        try proc.run()

        // The drain and the reap run OFF this thread so the CALLER can be
        // bounded. Both are unbounded in themselves: the reads return at EOF
        // and `exited.wait()` returns only once the child has been reaped, and
        // a grandchild that inherited a write end defers EOF indefinitely — no
        // signal to the direct child closes that. `CLIOneShot.finishSlack` documents exactly
        // that residue and is reused for it. What the bound buys here:
        // `startSession` holds `isCreatingWorktree` true and shows
        // `SpawningOverlay` across this whole call, so one wedged `git` used to
        // strand the launcher with no route back and nothing logged.
        let output = OutputBox()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            let group = DispatchGroup()
            if let stdoutPipe {
                queue.async(group: group) {
                    output.out = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                }
            }
            queue.async(group: group) {
                output.err = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            }
            group.wait()
            // `terminationStatus` is readable once this returns. Measured
            // (200 runs, a non-zero status read back correctly), not
            // documented — `NSTask.h` promises only that `waitUntilExit` does
            // not wait for the handler to finish.
            exited.wait()
            reaped.set()
            done.signal()
        }

        let slack = CLIOneShot.killGrace + CLIOneShot.finishSlack
        if done.wait(timeout: .now() + timeout + slack) == .timedOut {
            // Deliberately does NOT cancel the killer: the escalation is still
            // this call's only chance of freeing the parked threads. When it
            // cannot, the leak — both drains, the worker, the `Process` and its
            // descriptors — is the one `CLIOneShot.finishSlack` accepts, and it
            // is bounded here the same way it is there: worktree creation runs
            // a handful of commands the user asks for one at a time.
            //
            // Deliberately left unscoped. Two attempts to say WHICH of those
            // leaks on WHICH wedge each replaced a vague-but-true list with a
            // narrower false one — the second claimed the parked drains hold
            // the pipes, when on a reap stall no drain is parked at all and the
            // worker's own closure holds them. Every item above does leak on
            // some path; pinning them per path needs measuring each wedge, and
            // nobody has.
            let message = "\(executable) did not release its output within \(Int(timeout + slack))s"
            logger.error("\(message, privacy: .public)")
            throw NSError(domain: "GitWorktree", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        watchdog.cancel()
        killer.cancel()

        if timedOut.value {
            // The hint is per-executable: seeding used to run `/bin/cp`
            // through here, where "check git hooks" was actively misleading,
            // and a future non-git caller would be the same.
            let hint = executable.hasSuffix("git")
                ? " — check git hooks or LFS credential prompts"
                : ""
            let message = "\(executable) timed out after \(Int(timeout))s\(hint)"
            logger.error("\(message, privacy: .public)")
            throw NSError(domain: "GitWorktree", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
        }

        // Never `String(data:encoding:)`: a read that cuts a multi-byte
        // sequence makes the WHOLE buffer decode to nil, blanking a
        // diagnostic that is already the only clue about what failed.
        let stderr = String(decoding: output.err, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return CommandResult(status: proc.terminationStatus, stdout: output.out, stderr: stderr)
    }

    /// Refs to try, in order, when deciding what a new worktree branches FROM.
    ///
    /// Pure so the order can be pinned: it is the whole of the policy, and the
    /// order is the part that would rot silently. `origin/HEAD` first because
    /// it is the only entry that records what the remote SAID its default
    /// branch was, rather than guessing a name — it is a local cache written
    /// at clone time, so it can be absent or stale, which is why the two
    /// conventional names follow it. Remote before local, because a local
    /// `main` can be behind.
    static let baseRefCandidates = ["origin/HEAD", "origin/main", "origin/master", "main", "master"]

    /// What a new worktree should branch from, or nil when nothing resolves.
    ///
    /// **A nil result means "use HEAD", and that is the behaviour this function
    /// exists to stop being the default.** `git worktree add -b X <path>` with
    /// no start-point branches from the repository's HEAD — so a root that had
    /// drifted onto a feature branch silently grew every new worktree on top of
    /// that feature's work. Reported as "does it mean the new worktree will be
    /// created based on that branch…?", which is exactly what it meant.
    ///
    /// Matches `EnterWorktree`'s own `worktree.baseRef: fresh` default, so the
    /// two ways of making a worktree in this project agree about where work
    /// starts.
    static func defaultBaseRef(for repo: URL, timeout: TimeInterval = 15) -> String? {
        for candidate in baseRefCandidates {
            guard let result = try? runCommand(
                "/usr/bin/git",
                ["-C", repo.path, "rev-parse", "--verify", "--quiet", candidate],
                timeout: timeout,
                wantsStdout: true
            ), result.status == 0 else { continue }
            let resolved = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !resolved.isEmpty else { continue }
            return candidate
        }
        return nil
    }

    /// One branch a new worktree could start from.
    struct BaseCandidate: Equatable, Identifiable {
        /// What the user is shown — always the bare branch name.
        let name: String
        /// What is handed to `git worktree add`, which may be the remote copy.
        let ref: String
        var id: String { ref }
    }

    /// Merge local and remote branch names into one ordered, deduplicated list.
    ///
    /// Pure, because the two rules here are the whole of the policy and both
    /// are easy to get backwards.
    ///
    /// **The remote copy wins a tie, while the LOCAL name is displayed.** A
    /// local `main` can be behind `origin/main` by days, and starting a branch
    /// from a stale base is the quieter version of the bug this picker was
    /// added alongside — the work looks fine and only conflicts at merge. The
    /// user still thinks in "branch off main", so the name shown is `main`.
    ///
    /// Order within each source is the caller's commit-date sort. The two are
    /// CONCATENATED, remote first, so every remote entry outranks every
    /// local-only one whatever its date — a branch that exists only locally
    /// sorts below a remote one last touched a year ago. Accepted: the entry
    /// worth defaulting to is almost always a remote one, and the list is
    /// capped at `limit` rather than scanned.
    ///
    /// **The remote's own symbolic HEAD is dropped, and it does NOT look the
    /// way you would guess.** `refs/remotes/origin/HEAD` renders under
    /// `%(refname:short)` as the bare string `origin` — not `origin/HEAD` — so
    /// a filter written against the long form silently passes it through and
    /// the picker offers a branch called "origin" that duplicates whatever the
    /// default branch is. Shipped exactly that way, caught in a screenshot,
    /// and the probe had missed it because the FIXTURE used the guessed
    /// spelling too: a test written from the same wrong idea as the code
    /// agrees with it.
    static func mergeBaseCandidates(
        local: [String],
        remote: [String],
        limit: Int = 12
    ) -> [BaseCandidate] {
        var seen = Set<String>()
        var result: [BaseCandidate] = []
        for full in remote + local {
            let isRemote = full.hasPrefix("origin/")
            let name = isRemote ? String(full.dropFirst("origin/".count)) : full
            guard name != "HEAD", name != "origin", !name.isEmpty, !seen.contains(name)
            else { continue }
            seen.insert(name)
            result.append(BaseCandidate(name: name, ref: full))
            if result.count == limit { break }
        }
        return result
    }

    /// Branches a new worktree could start from, most recently committed first.
    static func baseCandidates(for repo: URL, limit: Int = 12, timeout: TimeInterval = 15) -> [BaseCandidate] {
        func names(_ refspace: String) -> [String] {
            guard let result = try? runCommand(
                "/usr/bin/git",
                ["-C", repo.path, "for-each-ref", "--sort=-committerdate",
                 "--format=%(refname:short)", refspace],
                timeout: timeout,
                wantsStdout: true
            ), result.status == 0 else { return [] }
            return String(decoding: result.stdout, as: UTF8.self)
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        return mergeBaseCandidates(
            local: names("refs/heads"),
            remote: names("refs/remotes/origin"),
            limit: limit
        )
    }

    /// Human-readable form of a base ref, for the chip that reports it.
    ///
    /// `origin/HEAD` names a symbolic ref, not a branch anyone thinks in, so it
    /// is resolved to what it points at before being shown.
    static func displayBaseRef(_ ref: String, for repo: URL, timeout: TimeInterval = 15) -> String {
        guard ref == "origin/HEAD" else {
            return ref.hasPrefix("origin/") ? String(ref.dropFirst("origin/".count)) : ref
        }
        guard let result = try? runCommand(
            "/usr/bin/git",
            ["-C", repo.path, "symbolic-ref", "--short", "--quiet", "refs/remotes/origin/HEAD"],
            timeout: timeout,
            wantsStdout: true
        ), result.status == 0 else { return "default" }
        let full = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !full.isEmpty else { return "default" }
        return full.hasPrefix("origin/") ? String(full.dropFirst("origin/".count)) : full
    }

    /// Whether a ref of this name already exists in `repo`.
    ///
    /// `git worktree add -b` creates a branch and fails outright if the name is
    /// taken. Since the hand-typed name field was removed there is no way for
    /// the user to resolve that collision, and it is reachable in the ordinary
    /// way: start two worktrees from the same prompt and the namer returns the
    /// same slug twice.
    static func refExists(_ name: String, in repo: URL, timeout: TimeInterval = 15) -> Bool {
        guard let result = try? runCommand(
            "/usr/bin/git",
            ["-C", repo.path, "rev-parse", "--verify", "--quiet", "refs/heads/\(name)"],
            timeout: timeout,
            wantsStdout: true
        ) else { return false }
        return result.status == 0
    }

    /// `branch` with a numeric suffix appended if needed to make it free.
    ///
    /// Bounded rather than looping forever: past `limit` the repo has that many
    /// branches on one slug and the caller is better off failing visibly than
    /// silently creating `foo-97`.
    static func uniqueBranchName(_ branch: String, in repo: URL, limit: Int = 20, root: URL = worktreesRoot) -> String {
        // The folder too: another repository of the same name files under the same parent.
        let name = worktreeRepository(for: repo).name
        func isTaken(_ candidate: String) -> Bool {
            refExists(candidate, in: repo)
                || FileManager.default.fileExists(atPath: worktreePath(repoName: name, branch: candidate, root: root).path)
        }
        guard isTaken(branch) else { return branch }
        for suffix in 2 ... limit {
            let candidate = "\(branch)-\(suffix)"
            if !isTaken(candidate) { return candidate }
        }
        return branch
    }

    /// The repository a new worktree is filed under: its name, and its main checkout
    /// when it has one, so `checkoutForRemovedWorktree` can find the checkout again.
    static func worktreeRepository(for repo: URL, timeout: TimeInterval = 5) -> (name: String, checkout: URL?) {
        worktreeRepository(for: repo, worktreeListPorcelainZ: worktreeListPorcelainZ(for: repo, timeout: timeout) ?? "",
                           isWorkingTree: { isGitRepo(URL(fileURLWithPath: $0)) }, isCheckout: { isMainCheckout(URL(fileURLWithPath: $0)) })
    }


    /// The parsing half. The first entry is the main checkout, or a git dir when git
    /// knows no working tree for it (measured): a bare `x.git` or `.bare`, a
    /// `--separate-git-dir` store, a submodule's `.git/modules/<name>`.
    static func worktreeRepository(
        for repo: URL, worktreeListPorcelainZ output: String,
        isWorkingTree: (String) -> Bool, isCheckout: (String) -> Bool
    ) -> (name: String, checkout: URL?) {
        guard let main = worktreeEntries(output).first else { return (repo.lastPathComponent, nil) }
        let url = URL(fileURLWithPath: main.path)
        if !main.bare, isWorkingTree(main.path) { return (url.lastPathComponent, isCheckout(main.path) ? url : nil) }
        if main.path.contains("/.git/modules/") { return (url.lastPathComponent, nil) }
        if url.pathExtension == "git" { return (url.deletingPathExtension().lastPathComponent, nil) }
        if url.lastPathComponent.hasPrefix(".") { return (url.deletingLastPathComponent().lastPathComponent, nil) }
        return (url.lastPathComponent, nil)
    }

    /// Where `createWorktree` puts a worktree: `<root>/<repo name>/<branch>`.
    static func worktreePath(repoName: String, branch: String, root: URL = worktreesRoot) -> URL {
        root.appendingPathComponent(repoName, isDirectory: true)
            .appendingPathComponent(branch.replacingOccurrences(of: "/", with: "-"), isDirectory: true)
    }

    static func worktreePath(repo: URL, branch: String, root: URL = worktreesRoot) -> URL {
        worktreePath(repoName: worktreeRepository(for: repo).name, branch: branch, root: root)
    }

    // MARK: - Worktree origins

    /// One key per worktree, so the GUI and the daemon never rewrite each other's records.
    private static func originKey(_ worktreePath: String) -> String { "canopy.worktreeOrigin:" + worktreePath }

    /// Records the main checkout a worktree was cut from ("" when it has none,
    /// e.g. a bare repository), so a removed worktree reopens there rather than in
    /// any checkout that shares its name. Keyed by real path, as the CLI records the cwd.
    static func recordOrigin(worktree: URL, checkout: URL?, defaults: UserDefaults = .standard) {
        defaults.set(checkout.map { realPath(of: $0) } ?? "", forKey: originKey(realPath(of: worktree)))
    }

    static func recordedOrigin(of worktree: URL, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: originKey(worktree.standardizedFileURL.path))
            ?? defaults.string(forKey: originKey(realPath(of: worktree)))
    }

    /// `baseRef` nil keeps git's own default, which is the repository's HEAD —
    /// see `defaultBaseRef` for why callers should almost never want that.
    static func createWorktree(
        repo: URL,
        branch: String,
        baseRef: String? = nil,
        timeout: TimeInterval = 120,
        root: URL = worktreesRoot,
        defaults: UserDefaults = .standard
    ) throws -> URL {
        let repository = worktreeRepository(for: repo)
        let worktreeURL = worktreePath(repoName: repository.name, branch: branch, root: root)
        let worktreesParent = worktreeURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(at: worktreesParent, withIntermediateDirectories: true)

        let result = try runCommand(
            "/usr/bin/git",
            ["-C", repo.path, "worktree", "add", "-b", branch, worktreeURL.path]
                + (baseRef.map { [$0] } ?? []),
            timeout: timeout
        )
        if result.status != 0 {
            let message = result.stderr.isEmpty
                ? "git worktree add failed (exit \(result.status))"
                : result.stderr
            // `.private`: git's stderr can name the worktree path, which the
            // success line at the end of this function already redacts. The
            // thrown copy stays public — it goes to the user's alert, not to
            // disk — so the cost here is that the reason is no longer readable
            // in the log without private-data logging on.
            logger.error("worktree add failed (status \(result.status)): \(message, privacy: .private)")
            throw NSError(
                domain: "GitWorktree",
                code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
        recordOrigin(worktree: worktreeURL, checkout: repository.checkout, defaults: defaults)
        logger.notice(
            "Created worktree at \(worktreeURL.path, privacy: .private) on branch \(branch, privacy: .public) from \(baseRef ?? "HEAD", privacy: .public)"
        )
        return worktreeURL
    }

    /// The branch a directory is on, or nil when there isn't one to name.
    ///
    /// Deliberately NOT the same source as the status bar's pill, which asks
    /// the running shim (`ShimProcess.detectVCSInfo`) and can therefore report
    /// jj bookmarks and a working-copy status. There is no shim on the launch
    /// screen — no session exists yet — so this is a plain read, and it is
    /// used only to tell the user which branch the prompt is about to run
    /// against.
    ///
    /// `rev-parse --abbrev-ref HEAD` answers the literal string `HEAD` on a
    /// detached checkout, which would render as a chip naming nothing. That is
    /// rejected here rather than at the call site, the same way the status
    /// bar's own reader rejects it.
    static func currentBranch(for dir: URL, timeout: TimeInterval = 5) -> String? {
        guard let result = try? runCommand(
            "/usr/bin/git",
            ["-C", dir.path, "rev-parse", "--abbrev-ref", "HEAD"],
            timeout: timeout,
            wantsStdout: true
        ), result.status == 0 else { return nil }
        let name = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "HEAD" else { return nil }
        return name
    }

    /// A repository's checkouts as `git worktree list` records them: the main checkout
    /// (nil for a bare repository) and every linked worktree whose directory still exists.
    struct Checkouts: Equatable {
        var main: String?
        var linked: [String]
        static let empty = Checkouts(main: nil, linked: [])
    }

    /// The checkouts of the repository `dir` is in. Empty outside a repository.
    static func checkouts(for dir: URL, timeout: TimeInterval = 5) -> Checkouts {
        worktreeListPorcelainZ(for: dir, timeout: timeout).map { checkouts(worktreeListPorcelainZ: $0) } ?? .empty
    }

    /// `git worktree list --porcelain -z` output, or nil (logged) when the read fails.
    static func worktreeListPorcelainZ(for dir: URL, timeout: TimeInterval = 5) -> String? {
        do {
            let result = try runCommand(
                "/usr/bin/git",
                ["-C", dir.path, "worktree", "list", "--porcelain", "-z"],
                timeout: timeout,
                wantsStdout: true
            )
            guard result.status == 0 else {
                // Not a repository is an answer, not a failure: file-link checks ask from any folder.
                if result.stderr.contains("not a git repository") { return nil }
                logger.notice("worktree list failed (status \(result.status)) in \(dir.path, privacy: .private): \(result.stderr, privacy: .private)")
                return nil
            }
            return String(decoding: result.stdout, as: UTF8.self)
        } catch {
            logger.notice("worktree list failed in \(dir.path, privacy: .private): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Every path git tracks in the checkout at `root`, submodules included; nil when the
    /// read fails.
    static func trackedPaths(in root: String, timeout: TimeInterval = 10) -> [String]? {
        guard let result = try? runCommand("/usr/bin/git", ["-C", root, "ls-files", "-z", "--recurse-submodules"],
                                           timeout: timeout, wantsStdout: true),
              result.status == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\0").map(String.init)
    }

    /// `origin`'s URL for the repository at `root`, or nil.
    static func originURL(of root: String, timeout: TimeInterval = 5) -> String? {
        guard let result = try? runCommand("/usr/bin/git", ["-C", root, "remote", "get-url", "origin"],
                                           timeout: timeout, wantsStdout: true),
              result.status == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the checkout at `root` has its HEAD on a branch of `origin`, so it came from
    /// that repository rather than a fork or a local merge. False when the read fails.
    static func headIsOnOrigin(_ root: String, timeout: TimeInterval = 10) -> Bool {
        guard let result = try? runCommand("/usr/bin/git", ["-C", root, "branch", "-r", "--contains", "HEAD",
                                                            "--format=%(refname)"],
                                           timeout: timeout, wantsStdout: true),
              result.status == 0 else { return false }
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n")
            .contains { $0.hasPrefix("refs/remotes/origin/") }
    }

    /// The parsing half, given `git worktree list --porcelain -z` output: NUL-terminated
    /// fields, an empty field between entries. `-z` because without it a path is not quoted,
    /// so a newline in one cuts it short. Paths are symlink-resolved.
    static func checkouts(worktreeListPorcelainZ output: String) -> Checkouts {
        let paths = worktreeEntries(output).map { $0.bare || $0.prunable ? nil : $0.path }
        guard let first = paths.first else { return .empty }
        return Checkouts(main: first, linked: paths.dropFirst().compactMap { $0 })
    }

    private static func worktreeEntries(_ output: String) -> [(path: String, bare: Bool, prunable: Bool)] {
        var entries: [(path: String, bare: Bool, prunable: Bool)] = []
        var fields: [String] = []
        for field in output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init) + [""] {
            guard field.isEmpty else { fields.append(field); continue }
            defer { fields = [] }
            guard let line = fields.first(where: { $0.hasPrefix("worktree ") }) else { continue }
            let path = URL(fileURLWithPath: String(line.dropFirst("worktree ".count)))
                .standardizedFileURL.resolvingSymlinksInPath().path
            entries.append((path, fields.contains("bare"),
                            fields.contains { $0 == "prunable" || $0.hasPrefix("prunable ") }))
        }
        return entries
    }

    /// Whether `p` is `root` or inside it; a name that only shares the prefix is not.
    static func isUnder(_ root: String, _ p: String) -> Bool { p == root || p.hasPrefix(root + "/") }

    /// Whether a file link may open `path` from a session in `workingDirectory`: under the
    /// working directory, or — when the session sits at the main checkout's root or inside a
    /// linked worktree — under any checkout of the repository. All paths symlink-resolved.
    static func isOpenFileAllowed(path: String, workingDirectory wd: String, checkouts: Checkouts) -> Bool {
        if isUnder(wd, path) { return true }
        guard wd == checkouts.main || checkouts.linked.contains(where: { isUnder($0, wd) }) else { return false }
        return ([checkouts.main].compactMap { $0 } + checkouts.linked).contains { isUnder($0, path) }
    }

    /// The checkout a linked worktree's git dir hangs off, or nil when the two
    /// are the same (not a linked worktree) or the common dir is not a `.git` folder.
    static func checkout(gitDir: String, commonDir: String) -> URL? {
        guard !commonDir.isEmpty, gitDir != commonDir else { return nil }
        let common = URL(fileURLWithPath: commonDir)
        guard common.lastPathComponent == ".git" else { return nil }
        return common.deletingLastPathComponent()
    }

    /// The main checkout a linked worktree was added from, but only when `dir` is
    /// the linked worktree's own top level: EnterWorktree refuses any other path,
    /// and a subfolder left in the checkout would edit the checkout.
    static func checkoutOfWorktreeRoot(_ dir: URL, timeout: TimeInterval = 5) -> URL? {
        guard let result = try? runCommand(
            "/usr/bin/git",
            ["-C", dir.path, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"],
            timeout: timeout,
            wantsStdout: true
        ), result.status == 0 else { return nil }
        return checkoutOfWorktreeRoot(dir, revParse: String(decoding: result.stdout, as: UTF8.self))
    }

    /// The checkout root containing `dir`, or nil when `dir` is not in a work tree.
    static func topLevel(of dir: URL, timeout: TimeInterval = 5) -> URL? {
        guard let result = try? runCommand("/usr/bin/git", ["-C", dir.path, "rev-parse", "--show-toplevel"],
                                           timeout: timeout, wantsStdout: true),
              result.status == 0 else { return nil }
        let path = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The parsing half, given `rev-parse --show-toplevel --git-dir --git-common-dir` output.
    static func checkoutOfWorktreeRoot(_ dir: URL, revParse: String) -> URL? {
        let lines = revParse.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 3,
              URL(fileURLWithPath: lines[0]).resolvingSymlinksInPath().path
                == dir.resolvingSymlinksInPath().standardizedFileURL.path
        else { return nil }
        return checkout(gitDir: lines[1], commonDir: lines[2])
    }

    // MARK: - Seeding a fresh worktree (probe-reachable helpers)

    /// A fresh worktree contains only tracked files, so **it usually cannot
    /// build**: the artifacts a project needs are precisely the ones it
    /// gitignores. Measured on this machine — Xcode projects generated by
    /// xcodegen (`Canopy.xcodeproj` is gitignored here), `node_modules`, and
    /// Unity's `Library`, whose cold reimport costs tens of minutes.
    ///
    /// The fix is APFS `clonefile(2)`, called directly: copy-on-write, so the
    /// copy costs only metadata until the two sides diverge. Measured on a
    /// 132 GB / 100,509-file `references/input` tree (OPENHUB, on `studio`):
    /// **2.88 s and 95 MB of real disk** (`df` delta; `du` cannot see shared
    /// blocks and reports the full 132 GB on both sides). That is what makes
    /// seeding cheap enough to do unconditionally rather than per-ecosystem.
    ///
    /// It used to shell out to `cp -Rc` — the same syscall, one process per
    /// entry — and that shape cost 20.7 s on the same repo (1,842 entries,
    /// 1,499 cloned, logged 2026-09-16). The process spawns were not the
    /// main cost, though the first draft of this note said so: `cp -Rc` on
    /// the whole tree in ONE process still took 13.5 s, because `cp` walks
    /// the tree in user space and clones file by file (~8,000 files/s),
    /// while a single directory-level `clonefile(2)` recurses in the kernel
    /// (~35,000 files/s).
    ///
    /// The list is not configured anywhere: `git ls-files -o -i` already knows
    /// it, so this needs no equivalent of Orca's `orca.yaml
    /// worktree.sharedDirectories` / `.worktreeinclude`. What that buys is
    /// working on the first try for a stack nobody taught it about.
    ///
    /// **This is a snapshot, not a share.** The two copies diverge after
    /// creation, which is right for a cache (Unity revalidates `Library`) and
    /// merely a good starting point for `node_modules`, which the branch's own
    /// `install` then reconciles incrementally.
    ///
    /// Cost scales with inode count, not bytes: ~35,000 files/s measured, so
    /// even a large `node_modules` is a few seconds.
    enum SeedPlan: Equatable {
        /// Regular file, directory, or symlink — `clonefile(2)` with
        /// `CLONE_NOFOLLOW`.
        case clone
        /// Symlink to the original instead of recreating it.
        case link
        /// Unreachable from `plan(for:)` today — every `FileAttributeType`
        /// maps to `.clone` or `.link`. Entries are skipped by `shouldSeed`
        /// and by the two guards in `seedIgnoredFiles`, not here, so a reader
        /// debugging a skipped entry should look there.
        case skip
    }

    /// First path components that must never be seeded.
    ///
    /// `.jj` is the one that would actively break things rather than merely
    /// waste time: this repo is jj-colocated, `.jj/` sits beside `.git/` at
    /// the root and IS gitignored, and a linked worktree carrying its own copy
    /// of it is not a state jj can make sense of.
    ///
    /// `.DS_Store` is only noise, and is listed to keep it out of the counts.
    static let seedDenyList: Set<String> = [".git", ".jj", ".DS_Store"]

    /// Directories that hold OTHER worktrees, denied by path prefix.
    ///
    /// Each entry is a full checkout, so seeding one of these copies every
    /// sibling worktree into the new one. Both spellings are in use here:
    /// `.claude/worktrees` is what this project's worktrees actually sit under
    /// (measured, 73 of 76 on this machine) and what `EnterWorktree` creates,
    /// and `.worktrees` is the `using-git-worktrees` skill's own default.
    ///
    /// A prefix rather than a first-component match, because `.claude` as a
    /// whole must stay seedable — `.claude/settings.local.json` is ignored too
    /// and is exactly the kind of thing a worktree wants.
    ///
    /// `seedIgnoredFiles` separately rejects any entry that contains the
    /// destination by path. The two are not redundant and neither subsumes the
    /// other: this list stops SIBLING worktrees, which the path check cannot
    /// see, and the path check stops a repo whose worktrees live somewhere
    /// this list has never heard of.
    static let seedDenyPrefixes: [String] = [".claude/worktrees", ".worktrees"]

    /// Whether one `git ls-files` entry is worth seeding.
    ///
    /// The first-component match is what makes `.jj/repo/store` fall to the
    /// same rule as a bare `.jj/`: git emits the collapsed form when the whole
    /// directory is ignored and individual paths under it when it is not, and
    /// only one of those two shapes would be caught by an exact comparison.
    static func shouldSeed(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let relative = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let first = relative.split(separator: "/").first else { return false }
        if seedDenyList.contains(String(first)) { return false }
        for prefix in seedDenyPrefixes
        where relative == prefix || relative.hasPrefix(prefix + "/") {
            return false
        }
        return true
    }

    /// How to reproduce one entry in the worktree.
    ///
    /// **A FIFO must be linked, never cloned, and this is not hypothetical
    /// here.** `clonefile(2)` refuses a named pipe given as the entry
    /// (`EINVAL`, measured; one nested inside a cloned directory is recreated
    /// empty, as `cp -Rc` did for both) — and 1Password's Environments feature
    /// mounts secrets as a FIFO at `<repo>/.env`. A recreated one is a pipe
    /// nothing ever writes to, so the first `dotenv` read in the worktree
    /// blocks forever: the app hangs with no error. Re-mounting is not an
    /// escape either, because 1Password caps a device at ten enabled local
    /// `.env` files and nothing on this side can free a slot. A symlink to
    /// the original works, because that FIFO is re-readable.
    ///
    /// Sockets and device nodes take the same branch for the weaker reason
    /// that a recreated one is meaningless; nothing has been measured there.
    /// Symlinks are NOT in that branch — `clonefile(2)` under `CLONE_NOFOLLOW`
    /// reproduces a symlink as a symlink (measured), which is already the
    /// right answer and costs nothing. The flag is what makes that true; the
    /// clone site says what happens without it.
    static func plan(for type: FileAttributeType) -> SeedPlan {
        switch type {
        case .typeRegular, .typeDirectory, .typeSymbolicLink:
            return .clone
        case .typeCharacterSpecial, .typeBlockSpecial, .typeSocket:
            return .link
        default:
            // `FileAttributeType` has no FIFO case, so a named pipe arrives as
            // `.typeUnknown`. That is exactly the case this branch exists for,
            // and it is why the default is `.link` rather than `.skip`.
            return .link
        }
    }

    struct SeedReport: Equatable {
        var cloned = 0
        var linked = 0
        var skipped = 0
        var failed = 0
        /// The entries behind `failed`, so the alert can name them: "3
        /// entries failed" is not actionable, and Console is the wrong place
        /// to send someone standing in front of the app.
        var failedEntries: [String] = []

        /// Set when the listing failed, so nothing was even attempted. A
        /// flag rather than a `failed` count because there is no entry to
        /// count — the loop never ran.
        var couldNotList = false

        var summary: String {
            "cloned \(cloned), linked \(linked), skipped \(skipped), failed \(failed)"
        }

        /// What to tell the user, or nil when everything arrived.
        ///
        /// Deliberately does not assert the files are missing. `failed` is
        /// reached from three sites carrying three distinct causes: a failed
        /// `stat`; a `createDirectory` or `createSymbolicLink` throw; and
        /// `clonefile(2)` returning non-zero. A failed `stat` has created
        /// nothing; the other two run after the parent directory exists, and
        /// the clone leaves nothing for its entry (measured, recorded at the
        /// clone site), so an empty parent can stand where the entry should
        /// be. Splitting the counter so this
        /// could be specific was considered and dropped: it would take those
        /// entries out of every existing reader of `failed`.
        ///
        /// "added" rather than "copied" because the `.link` plan is in here
        /// too, and a FIFO is symlinked rather than copied.
        ///
        /// A failed listing is reported too, through `couldNotList`.
        var failureNotice: String? {
            if couldNotList {
                // Hedged: the listing is what would have said whether this
                // repo ignores anything, so "nothing was added" is certain and
                // "you are missing files" is not knowable from here.
                return "Canopy could not list this repository's ignored files, "
                    + "so nothing was added to the new worktree. If the "
                    + "repository has build artifacts it does not track, a "
                    + "build here may fail until they are restored."
            }
            guard failed > 0 else { return nil }
            let attempted = cloned + linked + failed
            // Agrees with the SET, not the numerator: "1 of 5 entries", never
            // "1 of 5 entry". `attempted >= failed >= 1` here, so the singular
            // still reads correctly at "1 of 1 entry".
            let noun = attempted == 1 ? "entry" : "entries"
            let shown = failedEntries.prefix(SeedReport.noticeNameCap)
            var body = "\(failed) of \(attempted) ignored \(noun) could not be added "
                + "to the new worktree, or Canopy could not confirm they arrived."
            if !shown.isEmpty {
                body += "\n\n" + shown.map { "• \($0)" }.joined(separator: "\n")
                let rest = failedEntries.count - shown.count
                if rest > 0 { body += "\n• and \(rest) more" }
            }
            return body + "\n\nThe worktree is ready. A build that needs those "
                + "files may fail."
        }

        /// Enough to identify what is missing without turning the alert into a
        /// scrolling list; the count above still reports the true total.
        static let noticeNameCap = 5
    }

    /// Ignored entries under `repo`, as git reports them.
    ///
    /// `-z` rather than newline-separated output: without it git quotes any
    /// path containing a non-ASCII byte, a space, or a quote
    /// (`"Assets/\303\251.png"`), and the caller would then have to unquote C
    /// escapes correctly to avoid building a path to nothing. `--directory`
    /// collapses a wholly-ignored directory to one entry, which is what keeps
    /// `node_modules` a single `clonefile(2)` call instead of 100,000.
    static func ignoredEntries(repo: URL, timeout: TimeInterval = 60) throws -> [String] {
        let result = try runCommand(
            "/usr/bin/git",
            ["-C", repo.path, "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory"],
            timeout: timeout,
            wantsStdout: true
        )
        guard result.status == 0 else {
            // `.private` for the same reason the clone-failure line below is:
            // git's stderr here names the repository path and can name
            // individual ignored paths, and these lines reach disk.
            logger.notice("ls-files failed (status \(result.status)): \(result.stderr, privacy: .private)")
            // Throws rather than returning `[]`, which is what a repo that
            // ignores nothing returns — so a failed listing used to reach
            // `seedIgnoredFiles` as an all-zero report and say nothing while
            // NOTHING was seeded. The message carries the status only; git's
            // stderr stays in the line above, because the catch site logs this
            // description at `.public`.
            throw NSError(
                domain: "GitWorktree", code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey:
                            "git ls-files failed (exit \(result.status))"]
            )
        }
        return String(decoding: result.stdout, as: UTF8.self)
            .split(separator: "\0", omittingEmptySubsequences: true)
            .map { String($0) }
    }

    /// Copy the repo's ignored build artifacts into a fresh worktree.
    ///
    /// Never throws. A worktree that seeded nothing is the state every
    /// worktree was in before this existed — worse, but usable — so a failure
    /// here must not lose the user the worktree they asked for. Failures are
    /// counted and logged instead.
    @discardableResult
    static func seedIgnoredFiles(repo: URL, worktree: URL) -> SeedReport {
        var report = SeedReport()
        let entries: [String]
        do {
            entries = try ignoredEntries(repo: repo)
        } catch {
            report.couldNotList = true
            logger.notice("seed: could not list ignored entries: \(error.localizedDescription, privacy: .public)")
            return report
        }

        let fm = FileManager.default
        let destRoot = worktree.standardizedFileURL
        for entry in entries {
            let relative = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            guard shouldSeed(relative) else {
                report.skipped += 1
                continue
            }
            let source = repo.appendingPathComponent(relative).standardizedFileURL
            // The second of the two guards named on `seedDenyPrefixes`: refuse an
            // entry that IS the destination or contains it. Without this a
            // repo whose worktrees live under some other ignored directory
            // would copy the worktree into itself while writing into it.
            if destRoot.path == source.path || destRoot.path.hasPrefix(source.path + "/") {
                report.skipped += 1
                continue
            }
            let dest = worktree.appendingPathComponent(relative)
            // A fresh worktree holds only tracked files, so a collision means
            // the path is tracked on this branch and the ignored copy is not
            // the authority on it.
            guard !fm.fileExists(atPath: dest.path) else {
                report.skipped += 1
                continue
            }

            // A failed stat must NOT fall through to `.typeUnknown`: that case
            // is deliberately mapped to `.link` because it is how a FIFO
            // arrives, so an unreadable regular file would be reproduced as a
            // symlink INTO the source repo — edits in the worktree would then
            // write back into the root checkout, silently, counted as `linked`.
            guard let attrs = try? fm.attributesOfItem(atPath: source.path) else {
                report.failed += 1
                report.failedEntries.append(relative)
                logger.notice("seed: cannot stat \(relative, privacy: .private)")
                continue
            }
            let type = (attrs[.type] as? FileAttributeType) ?? .typeUnknown
            do {
                try fm.createDirectory(
                    at: dest.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                switch plan(for: type) {
                case .skip:
                    report.skipped += 1
                case .link:
                    try fm.createSymbolicLink(at: dest, withDestinationURL: source)
                    report.linked += 1
                case .clone:
                    // One syscall per entry; a directory is cloned recursively
                    // in the kernel. `clonefile(2)` fails when the filesystem
                    // cannot do it, which is the behaviour we want: falling
                    // back to a real byte copy would turn a seconds-long seed
                    // of a 100 GB directory into minutes of disk churn the
                    // user never asked for. A non-APFS volume gets no seed
                    // and a log line.
                    //
                    // `CLONE_NOFOLLOW` is load-bearing: without it a symlink
                    // entry is replaced by a copy of its target, and a
                    // dangling one fails `ENOENT` (both measured). With it the
                    // link is reproduced as a link, which is what `cp -R` did.
                    //
                    // Failure is per entry and leaves NOTHING behind (measured:
                    // a directory holding one mode-000 file fails `EACCES`
                    // with no destination at all), where `cp -Rc` used to
                    // place every readable sibling first. That is a trade, not
                    // an accident — the notice names the entry either way, and
                    // an absent directory is easier to reason about than a
                    // partial one.
                    if clonefile(source.path, dest.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                        report.cloned += 1
                    } else {
                        let reason = String(cString: strerror(errno))
                        report.failed += 1
                        report.failedEntries.append(relative)
                        logger.notice(
                            "seed: clone failed for \(relative, privacy: .private): \(reason, privacy: .public)"
                        )
                    }
                }
            } catch {
                report.failed += 1
                report.failedEntries.append(relative)
                // `.private` for the same reason: a Foundation file error
                // names the file and the folder it is in.
                logger.notice(
                    "seed: \(relative, privacy: .private) failed: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
        // `notice`, not `info`: `info` is ring-buffer only, and "why does this
        // worktree not build" is asked long after the fact.
        logger.notice("seed: \(report.summary, privacy: .public) into \(worktree.lastPathComponent, privacy: .private)")
        return report
    }
}
