import CryptoKit
import Foundation
import os.log

private let logger = Logger(subsystem: "sh.saqoo.Canopy", category: "ClaudeAccount")

/// A second Claude login, selected per session by pointing the CLI at another
/// `CLAUDE_CONFIG_DIR`. The default account is not an entry: it is `nil`
/// everywhere a `ClaudeAccount?` appears, and means "whatever the inherited
/// environment says" — normally `~/.claude`.
///
/// Measured against CLI 2.1.258 before this was built:
/// - The CLI keys its Keychain item by the config dir's path
///   (`Claude Code-credentials-<first 8 hex of sha256(path)>`), so a dir holds
///   its own login and an empty one reports `Not logged in` rather than
///   falling back to the default credential. Moving the dir loses the login.
/// - The path must be absolute; the CLI refuses a relative one.
/// - Transcripts land in `<dir>/projects`, which `ClaudeConfigDirSync` shares
///   by symlink.
/// - The extension reads `CLAUDE_CONFIG_DIR` itself and passes no token to the
///   CLI, so setting it on the shim is enough for both.
struct ClaudeAccount: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    /// Absolute path. Stored with `~` expanded.
    var configDir: String

    var configURL: URL { URL(fileURLWithPath: configDir, isDirectory: true) }

    /// The Keychain item the CLI keeps this login in: the default item's name
    /// plus the first 8 hex of sha256 of the path (measured on CLI 2.1.258,
    /// and against both dirs on this machine).
    var keychainService: String {
        let digest = SHA256.hash(data: Data(configDir.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(KeychainAuth.defaultService)-\(hex.prefix(8))"
    }
}

/// Where a login stands for starting a new session on it.
enum AccountAvailability: Equatable {
    case available
    /// No usable numbers: not fetched yet, or the fetch failed.
    case unknown
    case exhausted(limitLabel: String, resetsAt: Date?)
}

/// A new session was started on another login because the preferred one was
/// out of quota. Shown in the pane, so the switch is never silent.
struct AccountAutoSwitch: Equatable {
    let fromName: String
    let limitLabel: String
    let resetsAt: Date?
}

/// Picks the login a new session starts on: the preferred one
/// (`ClaudeAccountStore.defaultAccount()`) unless it is out of quota, in which case the first other login known to have quota left,
/// then one with no numbers yet. When every login is out, the preferred one —
/// the behaviour before this existed.
enum ClaudeAccountPicker {
    struct Choice: Equatable {
        let account: ClaudeAccount?
        let autoSwitch: AccountAutoSwitch?
    }

    static func pick(preferred: ClaudeAccount?,
                     accounts: [ClaudeAccount],
                     availability: (ClaudeAccount?) -> AccountAvailability) -> Choice {
        guard case .exhausted(let label, let resets) = availability(preferred) else {
            return Choice(account: preferred, autoSwitch: nil)
        }
        let candidates = AccountLimitBanner.targets(current: preferred, accounts: accounts).map(\.account)
        let chosen = candidates.first { availability($0) == .available }
            ?? candidates.first { availability($0) == .unknown }
        guard let chosen else { return Choice(account: preferred, autoSwitch: nil) }
        return Choice(account: chosen,
                      autoSwitch: AccountAutoSwitch(fromName: displayName(preferred),
                                                    limitLabel: label, resetsAt: resets))
    }

    /// The login a past session reopens on: the last one the user chose for it,
    /// else the one it began on, else the preferred one. Unlike `pick`, never
    /// another one for its quota: a conversation goes to another account only
    /// when the user says so, and `AccountLimitBanner` offers that.
    static func resumed(chosen: [String], owner: ClaudeLogin?, preferred: ClaudeAccount?,
                        accounts: [ClaudeAccount], login: (ClaudeAccount?) -> ClaudeLogin?) -> ClaudeAccount? {
        for id in chosen {
            if id.isEmpty { return nil }
            if let account = accounts.first(where: { $0.id == id }) { return account }
        }
        // The preferred one first: two entries can be signed in to the same account.
        let candidates = [preferred, nil] + accounts.map(Optional.some)
        if let owner, let match = candidates.first(where: { login($0) == owner }) { return match }
        return preferred
    }

    /// "Default" for the default login, as `AccountLimitBanner` names it.
    static func displayName(_ account: ClaudeAccount?) -> String { account?.name ?? "Default" }
}

enum ClaudeAccountStore {
    private static let accountsKey = "claudeAccounts"
    private static let defaultKey = "defaultClaudeAccountId"

    /// The sidebar row's context menu is built on every body evaluation, so
    /// `load()` is too; decode only when the stored bytes change. Settings writes
    /// them in the GUI, and the daemon has to see that.
    nonisolated(unsafe) private static var cached: (data: Data, accounts: [ClaudeAccount])?

    static func load() -> [ClaudeAccount] {
        guard let data = UserDefaults.standard.data(forKey: accountsKey) else { return [] }
        if let cached, cached.data == data { return cached.accounts }
        do {
            let accounts = try JSONDecoder().decode([ClaudeAccount].self, from: data)
            cached = (data, accounts)
            return accounts
        } catch {
            logger.error("Failed to decode Claude accounts: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    static func save(_ accounts: [ClaudeAccount]) {
        guard let data = try? JSONEncoder().encode(accounts) else {
            logger.error("Failed to encode Claude accounts")
            return
        }
        UserDefaults.standard.set(data, forKey: accountsKey)
    }

    static func account(id: String?) -> ClaudeAccount? {
        guard let id, !id.isEmpty else { return nil }
        return load().first { $0.id == id }
    }

    /// The account new sessions start on. Nil is the default login.
    static func defaultAccount() -> ClaudeAccount? {
        account(id: UserDefaults.standard.string(forKey: defaultKey))
    }

    static func defaultAccountId() -> String {
        UserDefaults.standard.string(forKey: defaultKey) ?? ""
    }

    static func setDefault(_ id: String?) {
        UserDefaults.standard.set(id ?? "", forKey: defaultKey)
    }

    static func delete(_ id: String) {
        save(load().filter { $0.id != id })
        if defaultAccountId() == id { setDefault(nil) }
    }

    /// `~` expanded and made absolute; nil for an empty or relative path,
    /// which the CLI would refuse, and for one `isSafeConfigDir` rejects.
    static func normalizedConfigDir(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
        return isSafeConfigDir(path) ? path : nil
    }

    /// Sync moves real entries aside and plants links, so it must only ever
    /// run on a directory of its own. Refused: the base dir itself or any
    /// directory inside it, and the home directory or any ancestor of it or
    /// of the base — typing `~` would otherwise rearrange the home folder.
    /// Compared after resolving symlinks, so an alias of the base is caught.
    /// An existing directory must also look like a config dir of its own —
    /// empty, holding `.claude.json` or `.canopy-aside`, or already holding a
    /// link into the base from an earlier sync — so pointing at a repo or
    /// `~/Documents` does not move its `CLAUDE.md` aside.
    static func isSafeConfigDir(_ path: String, base: URL = ClaudeConfigDirSync.baseLocations().dir,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        guard path.hasPrefix("/") else { return false }
        // Lowercased because APFS is case-insensitive by default: `~/.Claude`
        // is the base. Errs toward refusing on a case-sensitive volume.
        func resolved(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        }
        let dir = resolved(URL(fileURLWithPath: path, isDirectory: true))
        func isSameOrInside(_ a: String, _ b: String) -> Bool {
            a == b || a.hasPrefix(b == "/" ? "/" : b + "/")
        }
        let basePath = resolved(base)
        let homePath = resolved(home)
        if isSameOrInside(dir, basePath) { return false }
        if isSameOrInside(basePath, dir) || isSameOrInside(homePath, dir) { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        let meaningful = entries.filter { $0 != ".DS_Store" }
        let hasBaseLink = meaningful.contains { name in
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(
                atPath: (path as NSString).appendingPathComponent(name)) else { return false }
            return isSameOrInside(resolved(URL(fileURLWithPath: dest)), basePath)
        }
        return meaningful.isEmpty
            || meaningful.contains(".claude.json")
            || meaningful.contains(ClaudeConfigDirSync.asideDirName)
            || hasBaseLink
    }
}

/// The sessions the user moved to another login (`SessionStore.switchAccount`),
/// each with the logins they chose for it.
///
/// The CLI records in a transcript the login it began on. On another login it
/// refuses ("this session can't continue on your current sign-in"), and refuses
/// a `--fork-session` copy too, which keeps the record. With
/// `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1` the session continues under its own
/// id; `--allow-account-switch` does nothing in stream-json mode (measured on
/// CLI 2.1.358). The record stays, so the choice is stored for later starts.
/// `account-switch.js` sets the variable only on a CLI resuming one of these.
enum SwitchedAccountSessions {
    /// What the shim sets on the CLI.
    static let cliOverrideKey = "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"
    static let storageKey = "accountSwitchedSessions"
    static let maxEntries = 500

    /// `<session id> <account id>`, newest last; no account id is the default login.
    private struct Approval: Equatable {
        var session: String
        var account: String
        var stored: String { "\(session) \(account)" }

        init(session: String, account: String) {
            self.session = session
            self.account = account
        }

        init?(stored: String) {
            guard let space = stored.firstIndex(of: " ") else { return nil }
            self.init(session: String(stored[..<space]), account: String(stored[stored.index(after: space)...]))
        }
    }

    static func approve(_ sessionId: String, on account: ClaudeAccount?) {
        insert([Approval(session: sessionId, account: account?.id ?? "")])
    }

    static func isApproved(_ sessionId: String, on account: ClaudeAccount?) -> Bool {
        load().contains(Approval(session: sessionId, account: account?.id ?? ""))
    }

    /// The accounts chosen for a session, the latest first; "" is the default login.
    static func accountIds(for sessionId: String) -> [String] {
        load().filter { $0.session == sessionId }.map(\.account).reversed()
    }

    /// A copy of a conversation may go where the original may. Only for a copy:
    /// a rewind keeps the original login's record under a new id.
    static func copy(from source: String, to sessionId: String) {
        insert(load().filter { $0.session == source }.map { Approval(session: sessionId, account: $0.account) })
    }

    private static func insert(_ new: [Approval]) {
        guard !new.isEmpty else { return }
        let all = load().filter { !new.contains($0) } + new
        UserDefaults.standard.set(all.suffix(maxEntries).map(\.stored), forKey: storageKey)
    }

    private static func load() -> [Approval] {
        (UserDefaults.standard.stringArray(forKey: storageKey) ?? []).compactMap(Approval.init(stored:))
    }
}

/// Keeps an account's config dir sharing everything with the default one
/// except the login itself.
///
/// Every top-level entry of the base dir is linked into the account's dir, so
/// CLAUDE.md, rules, hooks, skills, output styles and `projects` stay one copy
/// and edits show up in both. What cannot be linked is `.claude.json`: it
/// lives in the account's dir and holds that account's `oauthAccount`. Its
/// user-scope `mcpServers` are copied over from the base instead, since that
/// is the only place the CLI keeps them.
enum ClaudeConfigDirSync {
    /// Entries that belong to one login and must not be shared. `backups`
    /// holds copies of `.claude.json`, which would mix the two accounts'.
    static let unsharedEntries: Set<String> = [".claude.json", "backups", ".DS_Store"]

    /// Where a real entry the account dir already had goes when it is
    /// replaced by a link — moved, never deleted.
    static let asideDirName = ".canopy-aside"

    /// The default config dir and the `.claude.json` that goes with it,
    /// honouring an inherited `CLAUDE_CONFIG_DIR` the same way
    /// `ClaudeAccountInfo.current()` does.
    static func baseLocations() -> (dir: URL, json: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            return (url, url.appendingPathComponent(".claude.json"))
        }
        return (home.appendingPathComponent(".claude", isDirectory: true),
                home.appendingPathComponent(".claude.json"))
    }

    /// Runs before every shim spawn on this account. A failure skips that
    /// entry, not the session.
    static func sync(_ account: ClaudeAccount) {
        let (baseDir, baseJSON) = baseLocations()
        let dir = account.configURL
        guard ClaudeAccountStore.isSafeConfigDir(account.configDir, base: baseDir) else {
            logger.error("Refusing to sync account \(account.name, privacy: .public): its directory overlaps the default config or home directory, or is not a config directory")
            return
        }
        linkEntries(from: baseDir, into: dir)
        syncMCPServers(from: baseJSON, into: dir.appendingPathComponent(".claude.json"))
    }

    static func linkEntries(from base: URL, into dir: URL) {
        let fm = FileManager.default
        // One spelling for both the links written and the stale-link sweep.
        let baseDir = base.standardizedFileURL
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            logger.error("Cannot create account dir: \(error.localizedDescription, privacy: .public)")
            return
        }
        let baseNames: [String]
        do {
            baseNames = try fm.contentsOfDirectory(atPath: baseDir.path)
        } catch {
            logger.error("Cannot list base config dir: \(error.localizedDescription, privacy: .public)")
            return
        }
        let wanted = Set(baseNames).subtracting(unsharedEntries)
        for name in wanted {
            let link = dir.appendingPathComponent(name)
            let target = baseDir.appendingPathComponent(name).path
            // Any existing link is left alone.
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil { continue }
            if fm.fileExists(atPath: link.path) {
                // A real entry — usually one the CLI created when the account
                // was logged in, before anything was linked. Moved aside so
                // the shared copy wins and nothing is lost.
                let aside = dir.appendingPathComponent(asideDirName, isDirectory: true)
                do {
                    try fm.createDirectory(at: aside, withIntermediateDirectories: true)
                    let dest = aside.appendingPathComponent("\(name)-\(Int(Date().timeIntervalSince1970))")
                    try fm.moveItem(at: link, to: dest)
                    logger.notice("Moved account-local \(name, privacy: .public) aside to share the default one")
                } catch {
                    logger.error("Cannot move \(name, privacy: .public) aside: \(error.localizedDescription, privacy: .public)")
                    continue
                }
            }
            do {
                try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            } catch {
                logger.error("Cannot link \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        // Links into the base that should not be there: an entry that is gone
        // (so a deleted setting does not linger), or one of `unsharedEntries`
        // linked by hand.
        let basePrefix = baseDir.path + "/"
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !wanted.contains(name) {
            let link = dir.appendingPathComponent(name)
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: link.path),
                  dest.hasPrefix(basePrefix),
                  unsharedEntries.contains(name) || !fm.fileExists(atPath: dest) else { continue }
            try? fm.removeItem(at: link)
        }
    }

    /// Copies the base's user-scope `mcpServers` into the account's
    /// `.claude.json` when they differ. The base is the source of truth, so a
    /// server added with `claude mcp add` under the account is replaced — add
    /// servers from the default login.
    ///
    /// The CLI rewrites this file too: a CLI write landing between this read
    /// and the swap is lost. Written only when the servers differ.
    static func syncMCPServers(from baseJSON: URL, into accountJSON: URL) {
        guard let baseData = try? Data(contentsOf: baseJSON),
              let base = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any]
        else {
            logger.warning("Base .claude.json unreadable; MCP servers not synced")
            return
        }
        let servers = (base["mcpServers"] as? [String: Any]) ?? [:]
        // Never overwrite a file we cannot read — it holds the login. Only a
        // file that does not exist yet starts empty.
        var account: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: accountJSON.path) {
            guard let data = try? Data(contentsOf: accountJSON),
                  let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                logger.error("Account .claude.json unreadable; MCP servers not synced")
                return
            }
            account = parsed
        }
        let current = (account["mcpServers"] as? [String: Any]) ?? [:]
        guard !NSDictionary(dictionary: current).isEqual(to: servers) else { return }
        account["mcpServers"] = servers
        do {
            let data = try JSONSerialization.data(withJSONObject: account, options: [.prettyPrinted])
            // Created 0600 before any byte lands — `mcpServers` can carry
            // secrets — then swapped in, so the file is never readable by
            // others and never half-written.
            let fm = FileManager.default
            let temp = accountJSON.deletingLastPathComponent()
                .appendingPathComponent(".claude.json.canopy-\(UUID().uuidString)")
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else {
                logger.error("Cannot create temp .claude.json: errno \(errno)")
                return
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                try? fm.removeItem(at: temp)
                throw error
            }
            // rename(2), not `replaceItemAt`: that one carries the old file's
            // mode over the new one.
            guard rename(temp.path, accountJSON.path) == 0 else {
                let code = errno
                try? fm.removeItem(at: temp)
                logger.error("Cannot replace account .claude.json: errno \(code)")
                return
            }
            logger.notice("Synced \(servers.count) MCP server(s) into an account's .claude.json")
        } catch {
            logger.error("Cannot write account .claude.json: \(error.localizedDescription, privacy: .public)")
        }
    }
}
