// Claude Duo — menubar usage tracker and account switcher for Claude Desktop.
//
// How it works:
//   * Claude Desktop keeps its login in Chromium storage (Cookies, Local Storage, ...)
//     plus a few `oauth:*` keys in config.json. A "profile" is a snapshot of exactly
//     those items; everything else (sessions, settings, workspaces) is left alone.
//   * Switching = quit Claude, snapshot the active profile, restore the target, relaunch.
//   * Usage is read per profile by decrypting its claude.ai `sessionKey` cookie
//     (key from the "Claude Safe Storage" keychain item) and calling
//     claude.ai/api/organizations/{org}/usage.

import AppKit
import CommonCrypto
import Security
import ServiceManagement
import SQLite3
import SwiftUI

// MARK: - Constants

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let claudeData = home.appendingPathComponent("Library/Application Support/Claude")
    static let claudeConfig = claudeData.appendingPathComponent("config.json")
    static let usageHistory = claudeData.appendingPathComponent("plan-usage-history.json")
    static let support = home.appendingPathComponent("Library/Application Support/ClaudeDuo")
    static let profiles = support.appendingPathComponent("profiles")
    static let backups = support.appendingPathComponent("backups")
    static let state = support.appendingPathComponent("state.json")
}

let claudeBundleID = "com.anthropic.claudefordesktop"
/// Files/dirs inside Claude's data dir that hold the signed-in account.
let authItems = ["Cookies", "Cookies-journal", "Local Storage", "Session Storage", "IndexedDB", "WebStorage"]
func isAuthConfigKey(_ key: String) -> Bool { key.hasPrefix("oauth:") || key == "lastKnownAccountUuid" }

/// Appends one line to switcher.log so a failed switch can be diagnosed after the fact. Never logs secrets.
var switchLogEnabled = true
func switchLog(_ message: String) {
    guard switchLogEnabled else { return }
    let url = Paths.support.appendingPathComponent("switcher.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    } else {
        try? data.write(to: url)
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Model

struct Usage: Codable, Equatable {
    var fiveHour: Double?
    var fiveHourResets: Date?
    var sevenDay: Double?
    var sevenDayResets: Date?
    var fetchedAt: Date
    var cached = false

    /// Utilization in percent, treating a window whose reset time has passed as empty.
    var fh: Double { (fiveHourResets.map { $0 < Date() } ?? false) ? 0 : (fiveHour ?? 0) }
    var sd: Double { (sevenDayResets.map { $0 < Date() } ?? false) ? 0 : (sevenDay ?? 0) }
}

struct Profile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var email: String?
    var orgId: String?
    var usage: Usage?
    var lastError: String?
    var desktop: DesktopOptions?
    var restartWindow: SessionRestartWindow?
    var restartIdleAttempted: Bool?
    var displayName: String {
        guard let email, name.contains(email) else { return name }
        let short = name.replacingOccurrences(of: email, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return short.isEmpty ? name : short
    }
}

enum SwitchMode: String, Codable, CaseIterable { case off, ask, auto }

/// What the menu bar item shows next to the usage ring.
enum MenuBarStyle: String, Codable, CaseIterable {
    case session, rings, both
    var title: String {
        switch self {
        case .session: return "5-hour only"
        case .rings: return "5-hour + weekly ring"
        case .both: return "5-hour and weekly %"
        }
    }
}

/// When to post a "Claude is ready again" notification at the 5-hour reset.
enum ResetAlerts: String, Codable, CaseIterable {
    case off, heavy, always
    var title: String {
        switch self {
        case .off: return "Off"
        case .heavy: return "After heavy use"
        case .always: return "Every reset"
        }
    }
}

struct Settings: Codable, Equatable {
    var mode: SwitchMode = .ask
    var threshold: Double = 90       // 5-hour % that triggers a switch
    var weeklyThreshold: Double = 98 // 7-day % that triggers a switch
    var pollMinutes: Double = 5
    var shareSessions = true         // show every account's Code & Cowork sessions on all accounts
    var shareScheduledTasks = false  // off by default: copying a task restarts it on the active account
    var switchChromeExtension = false // off by default: quits and reopens Chrome on every switch
    var chromeProfileDir: String?
    var parallelDesktops = false
    var useGlass = true
    var hideClaudeMenuBar = true
    var showClaudeStatus = true
    var menuBarStyle: MenuBarStyle = .rings
    var resetAlerts: ResetAlerts = .heavy
    var sessionRestartProfile: UUID?

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        mode = try c.decodeIfPresent(SwitchMode.self, forKey: .mode) ?? d.mode
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? d.threshold
        weeklyThreshold = try c.decodeIfPresent(Double.self, forKey: .weeklyThreshold) ?? d.weeklyThreshold
        pollMinutes = try c.decodeIfPresent(Double.self, forKey: .pollMinutes) ?? d.pollMinutes
        shareSessions = try c.decodeIfPresent(Bool.self, forKey: .shareSessions) ?? d.shareSessions
        shareScheduledTasks = try c.decodeIfPresent(Bool.self, forKey: .shareScheduledTasks) ?? d.shareScheduledTasks
        switchChromeExtension = try c.decodeIfPresent(Bool.self, forKey: .switchChromeExtension) ?? d.switchChromeExtension
        chromeProfileDir = try c.decodeIfPresent(String.self, forKey: .chromeProfileDir)
        parallelDesktops = try c.decodeIfPresent(Bool.self, forKey: .parallelDesktops) ?? false
        useGlass = try c.decodeIfPresent(Bool.self, forKey: .useGlass) ?? true
        hideClaudeMenuBar = try c.decodeIfPresent(Bool.self, forKey: .hideClaudeMenuBar) ?? true
        showClaudeStatus = (try? c.decodeIfPresent(Bool.self, forKey: .showClaudeStatus)) ?? d.showClaudeStatus
        menuBarStyle = (try? c.decodeIfPresent(MenuBarStyle.self, forKey: .menuBarStyle)) ?? d.menuBarStyle
        sessionRestartProfile = try? c.decodeIfPresent(UUID.self, forKey: .sessionRestartProfile)
        resetAlerts = (try? c.decodeIfPresent(ResetAlerts.self, forKey: .resetAlerts)) ?? d.resetAlerts
    }
}

struct AppState: Codable, Equatable {
    var profiles: [Profile] = []
    var activeId: UUID?
    var settings = Settings()
}

// MARK: - Chromium cookie decryption

enum ChromeCrypto {
    private static let lock = NSLock()
    private static var cachedKey: Data?

    static func key() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let k = cachedKey { return k }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Safe Storage",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let password = out as? Data else {
            throw AppError("Keychain access to “Claude Safe Storage” was denied (\(status)).")
        }
        let salt = Array("saltysalt".utf8)
        var derived = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let rc = password.withUnsafeBytes { pw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 pw.baseAddress!.assumingMemoryBound(to: CChar.self), password.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                 &derived, derived.count)
        }
        guard rc == kCCSuccess else { throw AppError("Key derivation failed") }
        cachedKey = Data(derived)
        return cachedKey!
    }

    /// Decrypts a macOS Chromium "v10" cookie. DB schema >= 24 prefixes the plaintext with SHA256(host).
    static func decrypt(_ blob: Data, hashPrefix: Bool) throws -> String {
        guard blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { throw AppError("Unsupported cookie encryption") }
        let cipher = Data(blob.dropFirst(3))
        let key = try key()
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var out = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var moved = 0
        let status = key.withUnsafeBytes { k in
            cipher.withUnsafeBytes { c in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                        k.baseAddress, key.count, iv, c.baseAddress, cipher.count, &out, out.count, &moved)
            }
        }
        guard status == kCCSuccess else { throw AppError("Cookie decryption failed") }
        var bytes = Array(out.prefix(moved))
        if hashPrefix && bytes.count >= 32 { bytes.removeFirst(32) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

enum CookieReader {
    /// SQLite's read-only backup includes committed WAL rows without editing the live database.
    static func read(db: URL, names: Set<String>) throws -> [String: String] {
        var source: OpaquePointer?, handle: OpaquePointer?
        guard sqlite3_open_v2(db.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let source { sqlite3_close(source) }
            throw AppError("Could not read the saved cookie store")
        }
        defer { sqlite3_close(source) }
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }
            throw AppError("Could not create a private cookie snapshot")
        }
        defer { sqlite3_close(handle) }
        guard let backup = sqlite3_backup_init(handle, "main", source, "main") else {
            throw AppError("Could not snapshot the cookie store")
        }
        sqlite3_busy_timeout(source, 1000)
        var copied = sqlite3_backup_step(backup, -1)
        for _ in 0..<10 where copied == SQLITE_BUSY || copied == SQLITE_LOCKED {
            sqlite3_sleep(50); copied = sqlite3_backup_step(backup, -1)
        }
        let finished = sqlite3_backup_finish(backup)
        guard copied == SQLITE_DONE, finished == SQLITE_OK else { throw AppError("Cookie store is busy; try again shortly") }

        var version = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT value FROM meta WHERE key='version'", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
            version = Int(String(cString: text)) ?? 0
        }
        sqlite3_finalize(stmt)

        let sql = "SELECT name, value, encrypted_value FROM cookies WHERE host_key IN ('.claude.ai','claude.ai')"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw AppError("Could not read cookie schema: \(String(cString: sqlite3_errmsg(handle)))")
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = String(cString: sqlite3_column_text(stmt, 0))
            guard names.contains(name) else { continue }
            if let v = sqlite3_column_text(stmt, 1), case let plain = String(cString: v), !plain.isEmpty {
                result[name] = plain
            } else if let blob = sqlite3_column_blob(stmt, 2) {
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 2)))
                result[name] = try ChromeCrypto.decrypt(data, hashPrefix: version >= 24)
            }
        }
        return result
    }
}

// MARK: - Usage API

func parseISODate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: s) { return d }
    // Drop fractional seconds of unusual length, e.g. 2026-10-22T15:00:00.123456+00:00
    let trimmed = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return f.date(from: trimmed)
}

struct FetchResult {
    var usage: Usage
    var orgId: String
    var email: String?
    var usageCheckedAfter: Date
    var sessionWindowEmpty: Bool
    var weeklyCapacityAvailable: Bool
}

enum UsageClient {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    static func get(_ path: String, sessionKey: String) async throws -> Any {
        var req = URLRequest(url: URL(string: "https://claude.ai" + path)!)
        req.setValue("sessionKey=\(sessionKey)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("web_claude_ai", forHTTPHeaderField: "anthropic-client-platform")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: return try JSONSerialization.jsonObject(with: data)
        case 401: throw AppError("Session expired — switch to this account and sign in again")
        case 403: throw AppError("claude.ai refused the request (HTTP 403)")
        default: throw AppError("claude.ai returned HTTP \(status)")
        }
    }

    static func pickOrg(sessionKey: String) async throws -> String {
        guard let orgs = try await get("/api/organizations", sessionKey: sessionKey) as? [[String: Any]], !orgs.isEmpty else {
            throw AppError("No organizations on this account")
        }
        func has(_ cap: String) -> [String: Any]? { orgs.first { ($0["capabilities"] as? [String])?.contains(cap) ?? false } }
        let org = has("claude_max") ?? has("claude_pro") ?? has("chat") ?? orgs[0]
        guard let uuid = org["uuid"] as? String else { throw AppError("Malformed organizations response") }
        return uuid
    }

    static func login(cookiesDB: URL) throws -> (sessionKey: String, org: String?) {
        guard FileManager.default.fileExists(atPath: cookiesDB.path) else {
            throw AppError("No saved login yet — switch to it once to capture")
        }
        let cookies = try CookieReader.read(db: cookiesDB, names: ["sessionKey", "lastActiveOrg"])
        guard let sk = cookies["sessionKey"], !sk.isEmpty else { throw AppError("Signed out (no session cookie)") }
        return (sk, cookies["lastActiveOrg"])
    }

    static func fetch(cookiesDB: URL, knownOrg: String?, wantEmail: Bool) async throws -> FetchResult {
        let usageCheckedAfter = Date()
        let (sk, cookieOrg) = try login(cookiesDB: cookiesDB)
        var org = cookieOrg ?? knownOrg
        var json: [String: Any]
        if let o = org, let j = try? await get("/api/organizations/\(o)/usage", sessionKey: sk) as? [String: Any] {
            json = j
        } else {
            let o = try await pickOrg(sessionKey: sk)
            org = o
            json = try await get("/api/organizations/\(o)/usage", sessionKey: sk) as? [String: Any] ?? [:]
        }

        func window(_ key: String) -> (Double?, Date?) {
            guard let w = json[key] as? [String: Any] else { return (nil, nil) }
            return ((w["utilization"] as? NSNumber)?.doubleValue, (w["resets_at"] as? String).flatMap(parseISODate))
        }
        let (fh, fhr) = window("five_hour")
        let (sd, sdr) = window("seven_day")
        var email: String?
        if wantEmail, let acct = try? await get("/api/account", sessionKey: sk) as? [String: Any] {
            let account = acct["account"] as? [String: Any] ?? acct
            email = account["email_address"] as? String
        }
        let rawSessionReset = (json["five_hour"] as? [String: Any])?["resets_at"]
        return FetchResult(usage: Usage(fiveHour: fh, fiveHourResets: fhr, sevenDay: sd, sevenDayResets: sdr, fetchedAt: Date()),
                           orgId: org!, email: email, usageCheckedAfter: usageCheckedAfter,
                           sessionWindowEmpty: json["five_hour"] is NSNull || (fh == 0 && (rawSessionReset == nil || rawSessionReset is NSNull)),
                           weeklyCapacityAvailable: json["seven_day"] is NSNull || (sd.map { $0 >= 0 && $0 < 100 } ?? false))
    }
}

/// Claude Desktop's own usage samples (plan-usage-history.json), used as a fallback per org.
enum UsageHistory {
    static func latestByOrg() -> [String: Usage] {
        guard let data = try? Data(contentsOf: Paths.usageHistory),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = json["samples"] as? [[String: Any]] else { return [:] }
        var out: [String: Usage] = [:]
        for s in samples {
            guard let org = s["org"] as? String, let t = (s["t"] as? NSNumber)?.doubleValue,
                  let u = s["u"] as? [String: Any] else { continue }
            let date = Date(timeIntervalSince1970: t > 1e12 ? t / 1000 : t)
            if let existing = out[org], existing.fetchedAt >= date { continue }
            out[org] = Usage(fiveHour: (u["fh"] as? NSNumber)?.doubleValue, sevenDay: (u["sd"] as? NSNumber)?.doubleValue,
                             fetchedAt: date, cached: true)
        }
        return out
    }
}

// MARK: - Claude Desktop control & snapshots

enum ClaudeDesktop {
    static var running: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID) }

    /// Asks Claude to quit and waits. Never force-kills: if Claude refuses (e.g. an unsaved dialog), we abort.
    static func quit() async throws {
        guard !running.isEmpty else { return }
        running.forEach { $0.terminate() }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 500_000_000)
            if running.isEmpty {
                try await Task.sleep(nanoseconds: 1_500_000_000) // let helpers flush to disk
                return
            }
        }
        throw AppError("Claude didn’t quit within 30s. Close it manually and try again.")
    }

    static func launch() {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID)
            ?? URL(fileURLWithPath: "/Applications/Claude.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

enum Snapshot {
    static let fm = FileManager.default

    static func readConfig(base: URL = Paths.claudeData) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: base.appendingPathComponent("config.json")) else { return [:] }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("Claude config.json is not an object")
        }
        return dict
    }

    static func writeConfig(_ dict: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: Paths.claudeConfig, options: .atomic)
    }

    /// Copies the current login out of Claude's data dir into `dir` (replacing it).
    static func capture(to dir: URL, base: URL = Paths.claudeData) throws {
        let tmp = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".partial")
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        for item in authItems {
            let src = base.appendingPathComponent(item)
            if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: tmp.appendingPathComponent(item)) }
        }
        let auth = try readConfig(base: base).filter { isAuthConfigKey($0.key) }
        try JSONSerialization.data(withJSONObject: auth, options: .prettyPrinted)
            .write(to: tmp.appendingPathComponent("auth-config.json"))
        try? fm.removeItem(at: dir)
        try fm.moveItem(at: tmp, to: dir)
    }

    /// Replaces Claude's login with the snapshot in `dir`, or signs out when `dir` is nil / missing.
    static func restore(from dir: URL?) throws {
        for item in authItems { try? fm.removeItem(at: Paths.claudeData.appendingPathComponent(item)) }
        var config = try readConfig().filter { !isAuthConfigKey($0.key) }
        if let dir, fm.fileExists(atPath: dir.path) {
            for item in authItems {
                let src = dir.appendingPathComponent(item)
                if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: Paths.claudeData.appendingPathComponent(item)) }
            }
            if let data = try? Data(contentsOf: dir.appendingPathComponent("auth-config.json")),
               let auth = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                config.merge(auth) { _, new in new }
            }
        }
        try writeConfig(config)
    }

    /// Safety copy of the current login before every switch; keeps the newest 5.
    static func backup() throws -> URL {
        try fm.createDirectory(at: Paths.backups, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dir = Paths.backups.appendingPathComponent(stamp)
        try capture(to: dir)
        let all = (try? fm.contentsOfDirectory(at: Paths.backups, includingPropertiesForKeys: nil)) ?? []
        for old in all.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(5) { try? fm.removeItem(at: old) }
        return dir
    }
}

// MARK: - Shared Code & Cowork sessions
//
// Claude Desktop files local sessions under <root>/<accountUuid>/<orgUuid>/ and only shows the
// active account's folder. While Claude is closed during a switch, we merge every account's
// sessions into every folder (newest .json wins, APFS clones so nothing is really duplicated).
// A session that disappeared from a folder since the last sync was deleted there; it is moved
// out of the other folders into a trash dir instead of being re-added.

struct SessionSyncResult {
    var copied = 0
    var trashed = 0
    var listItems = 0
    var summary: String {
        copied + trashed + listItems == 0 ? "Sessions already in sync"
            : "Synced sessions: \(copied) copied, \(trashed) removed, \(listItems) lists updated"
    }
}

enum SessionSync {
    static let roots = ["claude-code-sessions", "local-agent-mode-sessions"]
    static let uuidPattern = #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#
    static let fm = FileManager.default

    /// `base` is Claude's data dir; `store` holds the manifest, trash and backups.
    static func sync(base: URL = Paths.claudeData, store: URL = Paths.support,
                     ensure extra: [(account: String, org: String)] = [],
                     includeScheduledTasks: Bool = false) throws -> SessionSyncResult {
        let manifestURL = store.appendingPathComponent("session-manifest.json")
        var manifest = (try? JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: manifestURL))) ?? [:]
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var result = SessionSyncResult()

        // Read every folder first. A folder that can't be listed is unknown, not empty: treating it as empty
        // would look like deleted sessions and move healthy copies to the trash. So the whole round stops here,
        // before anything is created, moved, copied or deleted.
        for rootName in roots {
            let root = base.appendingPathComponent(rootName)
            guard fm.fileExists(atPath: root.path) else { continue }
            for folder in try accountFolders(root) { _ = try sessionIds(in: folder) }
        }

        for rootName in roots {
            let root = base.appendingPathComponent(rootName)
            guard fm.fileExists(atPath: root.path) else { continue }
            for (account, org) in extra {
                try fm.createDirectory(at: root.appendingPathComponent(account).appendingPathComponent(org),
                                       withIntermediateDirectories: true)
            }
            let folders = try accountFolders(root)
            guard folders.count > 1 else { continue }

            // id -> (folder, mtime) for every copy
            var copies: [String: [(folder: URL, mtime: Date)]] = [:]
            var present: [String: Set<String>] = [:]
            for folder in folders {
                let ids = try sessionIds(in: folder)
                present[folder.path] = Set(ids.keys)
                for (id, mtime) in ids { copies[id, default: []].append((folder, mtime)) }
            }

            // Deleted = listed for a folder last time but gone now.
            var deleted = Set<String>()
            for folder in folders {
                if let before = manifest[folder.path] { deleted.formUnion(Set(before).subtracting(present[folder.path] ?? [])) }
            }
            if !deleted.isEmpty {
                let trash = store.appendingPathComponent("session-trash").appendingPathComponent(stamp)
                for id in deleted {
                    for c in copies[id] ?? [] {
                        let dest = trash.appendingPathComponent(rootName)
                            .appendingPathComponent(c.folder.deletingLastPathComponent().lastPathComponent)
                            .appendingPathComponent(c.folder.lastPathComponent)
                        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                        for item in items(for: id, in: c.folder) {
                            try? fm.removeItem(at: dest.appendingPathComponent(item.lastPathComponent))
                            try fm.moveItem(at: item, to: dest.appendingPathComponent(item.lastPathComponent))
                        }
                        result.trashed += 1
                    }
                    copies[id] = nil
                }
            }

            // Newest copy wins; push it to every folder that is missing or older.
            for (id, list) in copies {
                guard let best = list.max(by: { $0.mtime < $1.mtime }) else { continue }
                for folder in folders where folder != best.folder {
                    let mine = list.first { $0.folder == folder }
                    if let mine, mine.mtime.timeIntervalSince(best.mtime) > -1 { continue }
                    for item in items(for: id, in: best.folder) {
                        try clone(item, to: folder.appendingPathComponent(item.lastPathComponent))
                    }
                    result.copied += 1
                }
            }

            for folder in folders { manifest[folder.path] = try Array(sessionIds(in: folder).keys).sorted() }

            if rootName == "claude-code-sessions" {
                try rebuildArchiveIndexes(folders)
                result.listItems += try mergeList(file: "backlog/tasks.json", key: "items", folders, &manifest)
                if includeScheduledTasks {
                    result.listItems += try mergeList(file: "scheduled-tasks.json", key: "scheduledTasks", folders, &manifest)
                }
            }
        }
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        return result
    }

    /// Claude's archive index goes stale once sessions are merged, so each folder's is rebuilt from its session files.
    static func rebuildArchiveIndexes(_ folders: [URL]) throws {
        for folder in folders {
            let archived = try sessionIds(in: folder).keys.filter { id in
                let file = folder.appendingPathComponent(id + ".json")
                let json = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                return json?["isArchived"] as? Bool == true
            }.sorted()
            let url = folder.appendingPathComponent("archived-sessions.idx")
            let current = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if ((current?["archived"] as? [String]) ?? []).sorted() == archived && (current != nil || archived.isEmpty) { continue }
            let data = try JSONSerialization.data(withJSONObject: ["v": 1, "archived": archived] as [String: Any])
            try data.write(to: url, options: .atomic)
        }
    }

    /// Merges a JSON file holding a list of `{id: ...}` items across folders; returns how many folders were rewritten.
    /// For an id in several folders the copy in the newest file wins; an id gone from a folder since the last
    /// sync was removed there, so it is removed everywhere.
    static func mergeList(file: String, key: String, _ folders: [URL], _ manifest: inout [String: [String]]) throws -> Int {
        struct Source { var folder: URL; var mtime: Date; var top: [String: Any]; var items: [[String: Any]] }
        var sources: [Source] = []
        for folder in folders {
            let url = folder.appendingPathComponent(file)
            guard fm.fileExists(atPath: url.path) else { continue }
            // An existing list that can't be read is unknown: stop rather than overwrite it with the others.
            guard let data = try? Data(contentsOf: url) else {
                throw AppError("Couldn’t read \(file) in \(folder.lastPathComponent), so it was left unchanged.")
            }
            guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            sources.append(Source(folder: folder, mtime: mtime, top: top, items: top[key] as? [[String: Any]] ?? []))
        }
        guard !sources.isEmpty else { return 0 }
        sources.sort { $0.mtime > $1.mtime }

        var deleted = Set<String>()
        for s in sources {
            if let before = manifest["\(s.folder.path)#\(file)"] {
                deleted.formUnion(Set(before).subtracting(s.items.compactMap { $0["id"] as? String }))
            }
        }
        var merged: [[String: Any]] = [], seen = Set<String>()
        for s in sources {
            for item in s.items {
                guard let id = item["id"] as? String, !deleted.contains(id), seen.insert(id).inserted else { continue }
                var winner = item
                // Run history only moves forward, whichever file won.
                for field in ["lastRunAt", "lastScheduledFor"] {
                    let times = sources.flatMap { $0.items }.filter { $0["id"] as? String == id }.compactMap { $0[field] as? String }
                    if let latest = times.max() { winner[field] = latest }
                }
                merged.append(winner)
            }
        }

        var rewritten = 0
        let ids = merged.compactMap { $0["id"] as? String }.sorted()
        for folder in folders {
            let existing = sources.first { $0.folder == folder }
            let url = folder.appendingPathComponent(file)
            var top = existing?.top ?? sources[0].top
            top[key] = merged
            let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
            let new = try JSONSerialization.data(withJSONObject: top, options: options)
            let old = try existing.map { try JSONSerialization.data(withJSONObject: $0.top, options: options) }
            if new != old {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .withoutEscapingSlashes])
                    .write(to: url, options: .atomic)
                rewritten += 1
            }
            manifest["\(folder.path)#\(file)"] = ids
        }
        return rewritten
    }

    /// <root>/<accountUuid>/<orgUuid> folders (skips non-account dirs like skills-plugin).
    /// Throws when it can't be read: sync must treat that as unknown, never as an empty folder.
    static func accountFolders(_ root: URL) throws -> [URL] {
        func uuidDirs(_ dir: URL) throws -> [URL] {
            try listing(dir, keys: [.isDirectoryKey]).filter {
                $0.lastPathComponent.range(of: uuidPattern, options: .regularExpression) != nil &&
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
        }
        return try uuidDirs(root).flatMap { try uuidDirs($0) }.sorted { $0.path < $1.path }
    }

    static func listing(_ dir: URL, keys: [URLResourceKey]?) throws -> [URL] {
        do { return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) }
        catch {
            throw AppError("Couldn’t read the session folder \(dir.lastPathComponent), so no sessions were moved or copied. (\(error.localizedDescription))")
        }
    }

    /// local_<id>.json files in a folder, with their modification dates. Throws when the folder can't be read.
    static func sessionIds(in folder: URL) throws -> [String: Date] {
        let files = try listing(folder, keys: [.contentModificationDateKey])
        var out: [String: Date] = [:]
        for f in files where f.lastPathComponent.hasPrefix("local_") && f.pathExtension == "json" {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            out[f.deletingPathExtension().lastPathComponent] = date
        }
        return out
    }

    /// The session's .json plus its sibling data folder (Cowork), when present.
    static func items(for id: String, in folder: URL) -> [URL] {
        [folder.appendingPathComponent(id + ".json"), folder.appendingPathComponent(id)]
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// Replaces `dest` with an APFS clone of `src` (falls back to a copy), keeping timestamps.
    static func clone(_ src: URL, to dest: URL) throws {
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".cs-\(UUID().uuidString)")
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE)
        guard copyfile(src.path, tmp.path, nil, flags) == 0 else {
            try? fm.removeItem(at: tmp)
            throw AppError("Couldn’t copy \(src.lastPathComponent) (errno \(errno))")
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: tmp, to: dest)
    }

    /// Clone-copies both session roots so a sync can be undone; keeps the newest 3.
    static func backup(base: URL = Paths.claudeData, store: URL = Paths.support) throws {
        let dir = store.appendingPathComponent("backups-sessions")
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = dir.appendingPathComponent(stamp)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for r in roots where fm.fileExists(atPath: base.appendingPathComponent(r).path) {
            try clone(base.appendingPathComponent(r), to: dest.appendingPathComponent(r))
        }
        let all = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for old in all.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(3) { try? fm.removeItem(at: old) }
    }
}

// MARK: - Claude in Chrome login
//
// The extension's tokens are memory-only, so they don't survive a Chrome restart. On startup it signs back in
// silently using the accountUuid and tokenOrg in chrome.storage.local (one LevelDB folder per Chrome profile) and
// Chrome's own claude.ai login, and fails if those two disagree. So both are swapped together while Chrome is
// closed. The cookies stay encrypted throughout: they are moved within one Chrome profile and never decrypted.
// Shortcuts and tasks saved in the extension live in the same folder, so they switch along with it.

enum ChromeExtension {
    static let id = "fcoeoabgfenejglbffodgkkbkcdhcgfn"
    static let bundleID = "com.google.Chrome"
    static let dataDir = Paths.home.appendingPathComponent("Library/Application Support/Google/Chrome")
    static let fm = FileManager.default

    static var running: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }

    static func storage(_ profile: String, chromeDir: URL) -> URL {
        chromeDir.appendingPathComponent(profile).appendingPathComponent("Local Extension Settings").appendingPathComponent(id)
    }

    /// Chrome profiles with the extension installed, as (folder, display name).
    static func profiles(chromeDir: URL = dataDir) -> [(dir: String, name: String)] {
        guard let data = try? Data(contentsOf: chromeDir.appendingPathComponent("Local State")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: [String: Any]] else { return [] }
        return cache.keys.sorted()
            .filter { fm.fileExists(atPath: chromeDir.appendingPathComponent($0).appendingPathComponent("Extensions").appendingPathComponent(id).path) }
            .map { ($0, cache[$0]?["name"] as? String ?? $0) }
    }

    /// Chrome's last used profile if it has the extension, else the first that does.
    static func suggestedProfile(chromeDir: URL = dataDir) -> String? {
        let all = profiles(chromeDir: chromeDir).map(\.dir)
        let local = (try? Data(contentsOf: chromeDir.appendingPathComponent("Local State"))).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if let last = (local?["profile"] as? [String: Any])?["last_used"] as? String, all.contains(last) { return last }
        return all.first
    }

    /// Moves Chrome's claude.ai cookies: saves the live rows to `saveTo`, then replaces them with `restoreFrom`'s
    /// (none = signed out of claude.ai). The replace is one transaction, so a failure leaves the cookies as they were.
    /// With `replace` false the live cookies are only copied, never changed.
    static func swapCookies(db path: URL, saveTo: URL?, restoreFrom: URL?, replace: Bool = true) throws {
        guard fm.fileExists(atPath: path.path) else { return }
        var db: OpaquePointer?
        // CREATE is for the ATTACHed snapshot file, which inherits these flags; the live DB is known to exist.
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { throw AppError("Couldn’t open Chrome’s cookies") }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        func run(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw AppError("Chrome cookie swap failed: \(String(cString: sqlite3_errmsg(db)))")
            }
        }
        func quoted(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: "''") + "'" }
        let hosts = "host_key = 'claude.ai' OR host_key LIKE '%.claude.ai'"
        if let saveTo {
            try fm.createDirectory(at: saveTo.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: saveTo)
            try run("ATTACH \(quoted(saveTo)) AS saved")
            try run("CREATE TABLE saved.cookies AS SELECT * FROM main.cookies WHERE \(hosts)")
            var check: OpaquePointer?
            var sessions = 0
            if sqlite3_prepare_v2(db, "SELECT count(*) FROM saved.cookies WHERE name = 'sessionKey'", -1, &check, nil) == SQLITE_OK,
               sqlite3_step(check) == SQLITE_ROW { sessions = Int(sqlite3_column_int(check, 0)) }
            sqlite3_finalize(check)
            switchLog("cookies: saved \(saveTo.deletingLastPathComponent().lastPathComponent.prefix(8)) hasSession=\(sessions > 0)")
            try run("DETACH saved")
        }
        guard replace else { return }
        let restore = restoreFrom.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        if let restore { try run("ATTACH \(quoted(restore)) AS target") }
        try run("BEGIN IMMEDIATE")
        do {
            try run("DELETE FROM main.cookies WHERE \(hosts)")
            if restore != nil { try run("INSERT INTO main.cookies SELECT * FROM target.cookies") }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// Asks Chrome to quit, then falls back to SIGTERM, which Chrome also treats as a clean exit and which
    /// restores tabs afterwards. Never force-kills, so if both fail the swap is abandoned.
    static func quit() async throws {
        func waitForExit(seconds: Int) async throws -> Bool {
            for _ in 0..<(seconds * 2) {
                try await Task.sleep(nanoseconds: 500_000_000)
                if running.isEmpty { return true }
            }
            return false
        }
        guard !running.isEmpty else { return switchLog("chrome: not running") }
        let accepted = running.map { $0.terminate() }
        switchLog("chrome: terminate accepted=\(accepted)")
        var exited = try await waitForExit(seconds: 6)
        if !exited {
            let pids = running.map(\.processIdentifier)
            switchLog("chrome: still running after terminate, sending SIGTERM to \(pids)")
            pids.forEach { kill($0, SIGTERM) }
            exited = try await waitForExit(seconds: 12)
        }
        switchLog("chrome: exited=\(exited)")
        guard exited else { throw AppError("Chrome didn’t quit, so the extension stayed on its current account.") }
        try await Task.sleep(nanoseconds: 1_500_000_000) // let Chrome release the LevelDB lock
    }

    static func reopen() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--restore-last-session"]
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    /// The Claude account the extension in this profile was last signed in to: the newest `accountUuid` value
    /// in its storage files. Values sit unencrypted in LevelDB, and newer files and later bytes win.
    static func liveAccount(profile: String, chromeDir: URL = dataDir) -> String? {
        let dir = storage(profile, chromeDir: chromeDir)
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["ldb", "log"].contains($0.pathExtension) }
            // LevelDB numbers files in write order; the .log holds the newest writes.
            .sorted { ($0.pathExtension == "log" ? 1 : 0, $0.lastPathComponent) < ($1.pathExtension == "log" ? 1 : 0, $1.lastPathComponent) }
        let key = Data("accountUuid".utf8)
        let uuid = try! NSRegularExpression(pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        var latest: String?
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            var start = data.startIndex
            while let r = data.range(of: key, in: start..<data.endIndex) {
                let window = data[r.upperBound..<min(r.upperBound + 64, data.endIndex)]
                let text = String(decoding: window, as: UTF8.self)
                if let m = uuid.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let range = Range(m.range, in: text) { latest = String(text[range]) }
                start = r.upperBound
            }
        }
        return latest
    }

    /// Saves the live login under the account it actually belongs to and restores `to`'s; an account with nothing
    /// saved comes up signed out. `accounts` maps Claude account UUIDs to switcher account ids, so a login that
    /// drifted out of step with Claude Desktop is never filed under the wrong account. Chrome must be closed.
    static func swap(profile: String, from: String?, to: String, accounts: [String: String]? = nil,
                     chromeDir: URL = dataDir, store: URL = Paths.support) throws {
        let live = storage(profile, chromeDir: chromeDir)
        func saved(_ account: String) -> URL {
            store.appendingPathComponent("chrome-extension").appendingPathComponent(account).appendingPathComponent(profile)
        }
        let hadLogin = fm.fileExists(atPath: live.path)
        let liveUuid = hadLogin ? liveAccount(profile: profile, chromeDir: chromeDir) : nil
        // Without a mapping (test hook) trust `from`; with one, file the login only under its real owner.
        let owner = accounts == nil ? from : liveUuid.flatMap { accounts?[$0] }
        switchLog("extension: live account=\(liveUuid?.prefix(8) ?? "none") owner=\(owner?.prefix(8) ?? "none") from=\(from?.prefix(8) ?? "none") to=\(to.prefix(8))")
        func savedCookies(_ account: String) -> URL { saved(account).appendingPathExtension("cookies.sqlite") }
        let cookies = chromeDir.appendingPathComponent(profile).appendingPathComponent("Cookies")
        if owner == to, hadLogin {
            // Already signed in to the target; just remember it, cookies included.
            try fm.createDirectory(at: saved(to).deletingLastPathComponent(), withIntermediateDirectories: true)
            try SessionSync.clone(live, to: saved(to))
            try swapCookies(db: cookies, saveTo: savedCookies(to), restoreFrom: nil, replace: false)
            return
        }
        let backups = store.appendingPathComponent("backups-chrome")
        let backup = backups.appendingPathComponent(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-"))
        // Cookies are backed up first and unconditionally: they are about to be replaced, and an unknown owner
        // (below) means there is no account to file them under.
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try swapCookies(db: cookies, saveTo: backup.appendingPathComponent(profile).appendingPathExtension("cookies.sqlite"), restoreFrom: nil, replace: false)
        if hadLogin {
            try SessionSync.clone(live, to: backup.appendingPathComponent(profile))
            let all = (try? fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)) ?? []
            for old in all.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(3) { try? fm.removeItem(at: old) }
        }
        if let owner, hadLogin {
            try fm.createDirectory(at: saved(owner).deletingLastPathComponent(), withIntermediateDirectories: true)
            try SessionSync.clone(live, to: saved(owner))
        }
        try swapCookies(db: cookies, saveTo: owner.map(savedCookies), restoreFrom: savedCookies(to))
        do {
            if fm.fileExists(atPath: saved(to).path) {
                try fm.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
                try SessionSync.clone(saved(to), to: live)
            } else if hadLogin {
                try fm.removeItem(at: live)
            }
        } catch {
            if hadLogin { try? SessionSync.clone(backup.appendingPathComponent(profile), to: live) }
            throw error
        }
    }

    static func forget(account: String, store: URL = Paths.support) {
        try? fm.removeItem(at: store.appendingPathComponent("chrome-extension").appendingPathComponent(account))
    }
}

// MARK: - Permissions

/// Touches everything the app needs so macOS asks for all of it during setup, not in the middle of a switch.
/// Each check is a plain read that triggers the system prompt if access hasn't been granted yet.
struct PermissionCheck: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var purpose: String
    var problem: String?
}

enum Permissions {
    static func check(includeChrome: Bool = true) -> [PermissionCheck] {
        func read(_ url: URL) -> String? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            do {
                _ = try Data(contentsOf: url, options: .mappedIfSafe)
                return nil
            } catch {
                switchLog("permissions: can't read \(url.lastPathComponent): \(error.localizedDescription)")
                return "macOS blocked access. Use Try Again and choose Allow, or turn on Full Disk Access for Claude Duo."
            }
        }
        var checks = [PermissionCheck(name: "Claude Desktop data", purpose: "To save and restore each account’s login",
                                      problem: read(Paths.claudeData.appendingPathComponent("Cookies")) ?? read(Paths.claudeConfig))]
        var keychain: String?
        do { _ = try ChromeCrypto.key() } catch { keychain = error.localizedDescription }
        checks.append(PermissionCheck(name: "“Claude Safe Storage” in Keychain", purpose: "To check usage on every account. Choose Always Allow.", problem: keychain))
        if includeChrome, FileManager.default.fileExists(atPath: ChromeExtension.dataDir.path) {
            let chrome = ChromeExtension.suggestedProfile().map { ChromeExtension.dataDir.appendingPathComponent($0).appendingPathComponent("Cookies") }
            let blocked = read(ChromeExtension.dataDir.appendingPathComponent("Local State")) ?? chrome.flatMap(read)
            checks.append(PermissionCheck(name: "Chrome data", purpose: "To switch the Claude in Chrome extension",
                                          problem: blocked == nil ? nil : "Needs Full Disk Access. Click Grant Access and drag the app into the list."))
        }
        return checks
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }

}

// MARK: - Full Disk Access helper
//
// macOS has no API to request Full Disk Access, and an app only shows up in that list once it's added. So this
// opens the list next to a small floating window holding the app's icon to drag in, then watches for the grant
// and closes itself once Chrome's data is readable.

enum AccessHelper {
    private static var panel: NSPanel?
    private static var timer: Timer?

    static var chromeReadable: Bool {
        (try? Data(contentsOf: ChromeExtension.dataDir.appendingPathComponent("Local State"))) != nil
    }

    @MainActor static func show(model: AppModel) {
        Permissions.openSettings()
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 290),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.title = "Give Full Disk Access"
            p.level = .floating
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.contentView = NSHostingView(rootView: AccessHelperView())
            panel = p
        }
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame, let p = panel {
            p.setFrameTopLeftPoint(NSPoint(x: visible.maxX - p.frame.width - 24, y: visible.maxY - 24))
        }
        panel?.orderFrontRegardless()
        switchLog("permissions: showing Full Disk Access helper")
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            guard chromeReadable else { return }
            timer?.invalidate()
            timer = nil
            panel?.close()
            switchLog("permissions: Chrome data readable")
            Task { @MainActor in await model.checkPermissions() }
        }
    }
}

struct AccessHelperView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("Drag this icon into the Full Disk Access list")
                .font(.system(size: 13, weight: .semibold)).multilineTextAlignment(.center)
            VStack(spacing: 4) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                    .resizable().frame(width: 64, height: 64)
                Text("ClaudeDuo").font(.system(size: 11, weight: .medium))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.claude.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
            .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
            .help("Drag into System Settings → Full Disk Access")
            VStack(alignment: .leading, spacing: 4) {
                Text("1. Drop it on the list in System Settings")
                Text("2. Confirm with Touch ID or your password")
                Text("3. Make sure its switch is on")
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Text("This window closes by itself once access works.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
            Button("Show in Finder Instead") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                .buttonStyle(.link).font(.system(size: 11))
        }
        .padding(16)
        .frame(width: 300)
    }
}

// MARK: - App model

@MainActor
final class AppModel: ObservableObject {
    @Published var state: AppState { didSet { if state != oldValue && !isDemo && !isSnapshot { save() } } }
    @Published var busy: String?
    @Published var lastRefresh: Date?
    @Published var sessionRestartStatus: String?
    @Published var lastSessionSync: String?
    @Published var permissions: [PermissionCheck] = []
    @Published var claudeMenuBarStatus: String?
    @Published var runningDesktops: Set<UUID> = []
    @Published var claudeStatus: ClaudeStatus?
    @Published var prompts: [SavedPrompt] = PromptStore.load()
    private var desktopTimer: Timer?
    private var statusTimer: Timer?
    private var pendingAlert: String?
    private var restartChrome = true
    var isSnapshot = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var timer: Timer?
    private var sessionRestartTimer: Timer?
    private var refreshing = false
    private var lastAutoPrompt: Date?

    init(autoRefresh: Bool = true) {
        if let data = try? Data(contentsOf: Paths.state), let s = try? JSONDecoder.app.decode(AppState.self, from: data) {
            state = s
        } else {
            state = AppState()
        }
        try? FileManager.default.createDirectory(at: Paths.profiles, withIntermediateDirectories: true)
        guard autoRefresh else { return }
        desktopTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateDesktopStatus() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: max(1, state.settings.pollMinutes) * 60, repeats: true) { [weak self] _ in
            Task { await self?.refreshAll() }
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { await self?.refreshClaudeStatus() }
        }
        scheduleSessionRestartCheck()
        if !state.settings.parallelDesktops { reconcileActiveAccount() }
        Task { await refreshClaudeStatus() }
        Task {
            applyClaudeMenuBarPreference()
            await checkPermissions()
            if !state.settings.parallelDesktops, state.settings.switchChromeExtension, permissions.contains(where: { $0.name == "Chrome data" && $0.problem != nil }) {
                AccessHelper.show(model: self)
            }
            await refreshAll()
        }
    }

    /// Runs off the main thread: each check can block on a system prompt until it's answered.
    func checkPermissions() async {
        // Chrome data (Full Disk Access) only matters for the extension switch, so it's checked only while that's on.
        let chrome = state.settings.switchChromeExtension && !state.settings.parallelDesktops
        permissions = await Task.detached { Permissions.check(includeChrome: chrome) }.value
    }

    var active: Profile? { state.profiles.first { $0.id == state.activeId } }

    /// Made-up accounts for README screenshots (`--snapshot out.png --demo`). Never saved.
    func loadDemo() {
        let now = Date()
        func usage(_ fh: Double, _ fhIn: Double, _ sd: Double, _ sdIn: Double) -> Usage {
            Usage(fiveHour: fh, fiveHourResets: now + fhIn * 3600, sevenDay: sd, sevenDayResets: now + sdIn * 3600, fetchedAt: now)
        }
        let personal = Profile(name: "Personal", email: "alex@example.com", usage: usage(42, 2.6, 18, 90))
        let work = Profile(name: "Work", email: "alex@acme.example", usage: usage(93, 0.7, 64, 40))
        let side = Profile(name: "Side Project", email: "alex.builds@example.com", usage: usage(3, 4.9, 27, 130))
        isDemo = true
        state = AppState(profiles: [work, personal, side], activeId: work.id, settings: state.settings)
    }

    /// Empty first-run state for screenshots. Never saved.
    func isDemoOnly() {
        isDemo = true
        state = AppState()
    }

    /// Demo data is never written to disk.
    private var isDemo = false

    var menuTitle: String {
        if state.settings.parallelDesktops { return "\(runningDesktops.count) open" }
        guard let u = active?.usage else { return "–" }
        return "\(Int(u.fh.rounded()))%"
    }

    func save() {
        try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        if let data = try? JSONEncoder.app.encode(state) { try? data.write(to: Paths.state, options: .atomic) }
    }

    func profileDir(_ id: UUID) -> URL { Paths.profiles.appendingPathComponent(id.uuidString) }

    func loginDirectory(_ id: UUID) -> URL {
        if state.settings.parallelDesktops { return DesktopStore.dataDirectory(id) }
        return id == state.activeId ? Paths.claudeData : profileDir(id)
    }

    // MARK: Refresh

    func refreshAll() async {
        guard !refreshing else { return }
        if busy == nil && !state.settings.parallelDesktops { reconcileActiveAccount() }
        refreshing = true
        defer { refreshing = false }
        let history = UsageHistory.latestByOrg()

        for p in state.profiles {
            let db = loginDirectory(p.id).appendingPathComponent("Cookies")
            let restartEnabled = state.settings.sessionRestartProfile == p.id
            let org = p.orgId, wantEmail = p.email == nil || restartEnabled
            let result = await Task.detached { try await UsageClient.fetch(cookiesDB: db, knownOrg: org, wantEmail: wantEmail) }.result
            guard let i = state.profiles.firstIndex(where: { $0.id == p.id }) else { continue }
            switch result {
            case .success(let r):
                state.profiles[i].usage = r.usage
                state.profiles[i].orgId = r.orgId
                if state.profiles[i].email == nil, let e = r.email { state.profiles[i].email = e }
                state.profiles[i].lastError = nil
                if restartEnabled {
                    await checkSessionRestart(profile: p.id, result: r)
                }
            case .failure(let e):
                state.profiles[i].lastError = e.localizedDescription
                if let org = state.profiles[i].orgId, let cached = history[org],
                   cached.fetchedAt > (state.profiles[i].usage?.fetchedAt ?? .distantPast) {
                    state.profiles[i].usage = cached
                }
            }
        }
        lastRefresh = Date()
        ResetNotifier.schedule(profiles: state.profiles, mode: state.settings.resetAlerts)
        evaluateAutoSwitch()
    }

    func setSessionRestartProfile(_ id: UUID?) {
        if let id, let profile = state.profiles.first(where: { $0.id == id }) {
            guard confirm("Start a new usage window for “\(profile.displayName)”?",
                          "When Claude confirms this account has an empty five-hour window, Claude Duo will send “\(SessionRestartCLI.prompt)” once through Claude Code. The message uses your Claude allowance.",
                          ok: "Enable") else { return }
        }
        state.settings.sessionRestartProfile = id
        for index in state.profiles.indices { state.profiles[index].restartWindow = nil }
        sessionRestartStatus = nil
        scheduleSessionRestartCheck()
        if id != nil { Task { await refreshAll() } }
    }

    private func scheduleSessionRestartCheck() {
        sessionRestartTimer?.invalidate()
        sessionRestartTimer = nil
        guard let id = state.settings.sessionRestartProfile,
              let window = state.profiles.first(where: { $0.id == id })?.restartWindow,
              window.sendAfter > Date() else { return }
        let timer = Timer(fire: window.sendAfter, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sessionRestartTimer = timer
    }

    private func checkSessionRestart(profile id: UUID, result: FetchResult) async {
        guard !isDemo, !isSnapshot, busy == nil, state.settings.sessionRestartProfile == id,
              let index = state.profiles.firstIndex(where: { $0.id == id }) else { return }
        guard let email = state.profiles[index].email, let resultEmail = result.email,
              email.caseInsensitiveCompare(resultEmail) == .orderedSame else {
            sessionRestartStatus = "Couldn’t verify the selected account’s identity"
            return
        }
        let now = Date()
        if let window = SessionRestartWindow.observe(result, at: now) {
            state.profiles[index].restartWindow = window
            state.profiles[index].restartIdleAttempted = nil
            scheduleSessionRestartCheck()
            sessionRestartStatus = "Waiting for the five-hour reset"
            return
        }
        let observedWindow = state.profiles[index].restartWindow
        guard state.profiles[index].restartIdleAttempted != true,
              let idleWindow = SessionRestartWindow.idle(result) else { return }
        let window = observedWindow.flatMap { $0.matches(result) ? $0 : nil } ?? idleWindow
        guard window.canSend(result, at: now) else { return }
        let root = Paths.support.appendingPathComponent("session-restart-attempts", isDirectory: true)
        guard let cli = SessionRestartCLI.locate(in: FileManager.default.temporaryDirectory) else {
            sessionRestartStatus = "Install the Claude Code CLI to send a restart message"
            return
        }
        let matchingLogin = await Task.detached { (try? cli.matches(window)) == true }.value
        guard state.settings.sessionRestartProfile == id, busy == nil,
              let currentIndex = state.profiles.firstIndex(where: { $0.id == id }),
              state.profiles[currentIndex].restartWindow == observedWindow,
              state.profiles[currentIndex].restartIdleAttempted != true,
              window.canSend(result, at: Date()) else { return }
        guard matchingLogin else {
            sessionRestartStatus = "Sign Claude Code in to this account and organization"
            return
        }
        do {
            let claimed = try window.claim(in: root)
            state.profiles[currentIndex].restartIdleAttempted = true
            guard claimed else {
                sessionRestartStatus = "Restart message already attempted for this reset"
                return
            }
            sessionRestartStatus = "Sending restart message…"
            let sent = await Task.detached { () -> Bool in
                do { try cli.send(); return true } catch { return false }
            }.value
            if state.settings.sessionRestartProfile == id {
                sessionRestartStatus = sent ? "Restart message sent" : "Restart delivery unconfirmed. This reset won’t be retried."
            }
        } catch {
            sessionRestartStatus = "Couldn’t record the restart attempt"
        }
    }

    // MARK: Auto-switch

    func evaluateAutoSwitch() {
        let s = state.settings
        guard !s.parallelDesktops, !DesktopStore.anyRunning(state.profiles) else { return }
        guard s.mode != .off, busy == nil, let cur = active, let u = cur.usage else { return }
        guard u.fh >= s.threshold || u.sd >= s.weeklyThreshold else { return }
        if let last = lastAutoPrompt, Date().timeIntervalSince(last) < 20 * 60 { return }

        let candidates = state.profiles
            .filter { $0.id != cur.id && $0.lastError == nil }
            .compactMap { p in p.usage.map { (p, $0) } }
            .filter { $0.1.fh < s.threshold - 10 && $0.1.sd < s.weeklyThreshold }
            .sorted { ($0.1.fh, $0.1.sd) < ($1.1.fh, $1.1.sd) }
        guard let (target, tu) = candidates.first else { return }
        lastAutoPrompt = Date()

        let reason = u.fh >= s.threshold ? "\(Int(u.fh))% of its 5-hour limit" : "\(Int(u.sd))% of its weekly limit"
        if s.mode == .ask {
            let ok = confirm("“\(cur.name)” is at \(reason)",
                             "Switch Claude Desktop to “\(target.name)” (5h \(Int(tu.fh))%, 7d \(Int(tu.sd))%)?\n\nClaude will quit and relaunch — running chats and Code sessions are interrupted.",
                             ok: "Switch")
            guard ok else { return }
        }
        Task { await switchTo(target.id) }
    }

    // MARK: Account actions

    func importCurrent(name: String) {
        let p = Profile(name: name)
        state.profiles.append(p)
        state.activeId = p.id
        Task { await refreshAll() }
    }

    func switchTo(_ id: UUID) async {
        guard !state.settings.parallelDesktops, !DesktopStore.anyRunning(state.profiles) else { return }
        guard busy == nil, id != state.activeId, let target = state.profiles.first(where: { $0.id == id }) else { return }
        reconcileActiveAccount()
        // A switch you just made shouldn't be undone by auto-switch, even onto an account near its limit.
        lastAutoPrompt = Date()
        switchLog("switch: to \(id.uuidString.prefix(8))")
        await perform("Switching to \(target.name)…") {
            try await self.swapLogin(to: self.profileDir(id), org: target.orgId, target: id, name: target.name)
            self.state.activeId = id
        }
    }

    func addAccount(name: String) async {
        if state.settings.parallelDesktops { await addDesktopAccount(name: name); return }
        guard !DesktopStore.anyRunning(state.profiles) else { return }
        guard busy == nil else { return }
        await perform("Signing out for new account…") {
            let p = Profile(name: name)
            try await self.swapLogin(to: nil, org: nil, target: p.id, name: name)
            self.state.profiles.append(p)
            self.state.activeId = p.id
        }
    }

    /// Quit Claude, save the active login, restore `dir` (nil = signed out), relaunch.
    private func swapLogin(to dir: URL?, org: String?, target: UUID, name: String) async throws {
        restartChrome = confirmChromeRestart(name: name)
        try await ClaudeDesktop.quit()
        let backup = try Snapshot.backup()
        do {
            if let cur = state.activeId { try Snapshot.capture(to: profileDir(cur)) }
            try Snapshot.restore(from: dir)
        } catch {
            try? Snapshot.restore(from: backup)
            ClaudeDesktop.launch()
            throw error
        }
        if state.settings.shareSessions { await syncSessions(org: org) }
        pendingAlert = await swapChromeExtension(to: target)
        ClaudeDesktop.launch()
    }

    /// Makes the active account match who Claude Desktop is really signed in as, so a login can never be
    /// captured under the wrong account (after a crash, a quit mid-switch, or signing in by hand).
    func reconcileActiveAccount() {
        guard !state.settings.parallelDesktops else { return }
        guard let live = (try? Snapshot.readConfig())?["lastKnownAccountUuid"] as? String else { return }
        for p in state.profiles where p.id != state.activeId {
            let url = profileDir(p.id).appendingPathComponent("auth-config.json")
            let config = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if config?["lastKnownAccountUuid"] as? String == live {
                switchLog("reconcile: Claude Desktop is on \(p.id.uuidString.prefix(8)), was marked \(state.activeId?.uuidString.prefix(8) ?? "none")")
                state.activeId = p.id
                return
            }
        }
    }

    /// Asks before anything quits, so Chrome closing is never a surprise. Also pauses an automatic switch until
    /// answered, because closing Chrome unattended could lose work. Returns false to leave Chrome alone.
    private func confirmChromeRestart(name: String) -> Bool {
        guard state.settings.switchChromeExtension, !ChromeExtension.running.isEmpty else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Restart Chrome to switch to “\(name)”?"
        a.informativeText = "Chrome has to restart so the Claude extension can load this account. It closes and reopens by itself with your tabs restored. Save anything you’re working on in Chrome first."
        a.addButton(withTitle: "Restart Chrome")
        a.addButton(withTitle: "Keep Chrome Open")
        let ok = a.runModal() == .alertFirstButtonReturn
        switchLog("extension: restart Chrome answered \(ok)")
        return ok
    }

    /// Never blocks a switch: returns what went wrong, if anything, so Claude still ends up on the new account.
    private func swapChromeExtension(to target: UUID) async -> String? {
        guard state.settings.switchChromeExtension else { switchLog("extension: toggle off"); return nil }
        guard restartChrome else { return "Chrome stayed open, so the Claude extension is still on its previous account. Switch again to restart it." }
        guard let profile = state.settings.chromeProfileDir ?? ChromeExtension.suggestedProfile() else {
            let blocked = FileManager.default.fileExists(atPath: ChromeExtension.dataDir.path)
                && (try? Data(contentsOf: ChromeExtension.dataDir.appendingPathComponent("Local State"))) == nil
            switchLog("extension: no profile found, macOS blocking Chrome data=\(blocked)")
            return blocked ? "Claude Duo needs Full Disk Access to switch the Chrome extension. Open the panel and click Grant Access."
                           : "No Chrome profile with the Claude extension was found."
        }
        busy = "Switching Chrome extension…"
        let wasRunning = !ChromeExtension.running.isEmpty
        switchLog("extension: profile=\(profile) chromeRunning=\(wasRunning)")
        do {
            try await ChromeExtension.quit()
        } catch {
            switchLog("extension: \(error.localizedDescription)")
            return error.localizedDescription
        }
        defer { if wasRunning { ChromeExtension.reopen() } }
        let from = state.activeId?.uuidString
        do {
            try ChromeExtension.swap(profile: profile, from: from, to: target.uuidString, accounts: claudeAccounts())
            switchLog("extension: swapped")
            return nil
        } catch {
            switchLog("extension: swap failed: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// Claude account UUID → switcher account id, from each account's saved login. Never from Claude Desktop's live
    /// config: mid-switch that already holds the target account, while the outgoing one was just saved.
    private func claudeAccounts() -> [String: String] {
        var map: [String: String] = [:]
        for p in state.profiles {
            let url = profileDir(p.id).appendingPathComponent("auth-config.json")
            let config = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if let uuid = config?["lastKnownAccountUuid"] as? String { map[uuid] = p.id.uuidString }
        }
        return map
    }


    /// Syncs without switching, e.g. to bring sessions to an account that just signed in for the first time.
    func promptSyncNow() {
        guard !state.settings.parallelDesktops, !DesktopStore.anyRunning(state.profiles) else { return }
        guard busy == nil, confirm("Sync Code sessions now?", "Claude Desktop will quit and relaunch — running chats and Code sessions are interrupted.", ok: "Sync") else { return }
        let org = active?.orgId
        Task {
            await perform("Syncing Code & Cowork sessions…") {
                try await ClaudeDesktop.quit()
                await self.syncSessions(org: org)
                ClaudeDesktop.launch()
            }
        }
    }

    /// Merges Code & Cowork sessions across accounts. Never blocks a switch: failures are only reported.
    private func syncSessions(org: String?) async {
        busy = "Syncing Code & Cowork sessions…"
        let account = (try? Snapshot.readConfig())?["lastKnownAccountUuid"] as? String
        let ensure = [account, org].allSatisfy { $0 != nil } ? [(account!, org!)] : []
        let includeTasks = state.settings.shareScheduledTasks
        let result = await Task.detached { () -> Result<SessionSyncResult, Error> in
            Result {
                try SessionSync.backup()
                return try SessionSync.sync(ensure: ensure, includeScheduledTasks: includeTasks)
            }
        }.value
        switch result {
        case .success(let r): lastSessionSync = r.summary
        case .failure(let e): lastSessionSync = "Session sync failed: \(e.localizedDescription)"
        }
    }

    @discardableResult
    func perform(_ label: String, _ work: @escaping () async throws -> Void) async -> Bool {
        busy = label
        do {
            try await work()
            busy = nil
            // Shown only after the caller's work, so the new active account is already saved.
            if let message = pendingAlert {
                pendingAlert = nil
                alert("Chrome extension not switched", message)
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await refreshAll()
            return true
        } catch {
            busy = nil
            alert("Couldn’t switch accounts", error.localizedDescription)
            return false
        }
    }

    func remove(_ id: UUID) {
        guard !state.settings.parallelDesktops else {
            alert("Account kept", "Separate desktop data is kept on this Mac. Close the desktop and use Show Desktop Data in Finder to archive it manually.")
            return
        }
        guard id != state.activeId else { return }
        try? FileManager.default.removeItem(at: profileDir(id))
        ChromeExtension.forget(account: id.uuidString)
        ResetNotifier.cancel(id)
        if state.settings.sessionRestartProfile == id { setSessionRestartProfile(nil) }
        state.profiles.removeAll { $0.id == id }
    }

    func rename(_ id: UUID, to name: String) {
        if let i = state.profiles.firstIndex(where: { $0.id == id }) { state.profiles[i].name = name }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            alert("Launch at login failed", error.localizedDescription + "\n\nMove the app to ~/Applications or /Applications first.")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Prompts

    func promptImport() {
        guard !state.settings.parallelDesktops else { return }
        if let name = promptText("Name this account", "Saves the account currently signed in to Claude Desktop.", "Account 1") {
            importCurrent(name: name)
        }
    }

    func promptAdd() {
        if let name = promptText("Add another account",
                                 state.settings.parallelDesktops
                                    ? "Creates a separate desktop with its own login. Your other accounts stay open. Sign in to the new account in its Claude window."
                                    : "Claude Desktop will quit and reopen signed out. Sign in with the new account — it’s saved automatically the next time you switch.",
                                 "Account \(state.profiles.count + 1)") {
            Task { await addAccount(name: name) }
        }
    }

    func promptSwitch(_ id: UUID) {
        if state.settings.parallelDesktops { openDesktop(id); return }
        guard let p = state.profiles.first(where: { $0.id == id }) else { return }
        if confirm("Switch to “\(p.name)”?", "Claude Desktop will quit and relaunch signed in as \(p.email ?? p.name).", ok: "Switch") {
            Task { await switchTo(id) }
        }
    }

    func promptRename(_ id: UUID) {
        guard let p = state.profiles.first(where: { $0.id == id }) else { return }
        if let name = promptText("Rename account", "", p.name) { rename(id, to: name) }
    }

    func promptRemove(_ id: UUID) {
        guard let p = state.profiles.first(where: { $0.id == id }) else { return }
        if confirm("Remove “\(p.name)”?", "Deletes its saved login from Claude Duo. The account itself is not affected.", ok: "Remove") {
            remove(id)
        }
    }
}

// MARK: - Dialog helpers

@MainActor func promptText(_ title: String, _ info: String, _ initial: String) -> String? {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = info
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = initial
    a.accessoryView = field
    a.addButton(withTitle: "OK")
    a.addButton(withTitle: "Cancel")
    a.window.initialFirstResponder = field
    guard a.runModal() == .alertFirstButtonReturn else { return nil }
    let s = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

@MainActor func confirm(_ title: String, _ info: String, ok: String) -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = info
    a.addButton(withTitle: ok)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}

@MainActor func alert(_ title: String, _ info: String) {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = info
    a.alertStyle = .warning
    a.runModal()
}

extension JSONEncoder { static let app: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .prettyPrinted; return e }() }
extension JSONDecoder { static let app: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }() }

// MARK: - Views

extension Color {
    static let claude = Duo.teal
    static func level(_ v: Double) -> Color {
        v >= 90 ? Color(red: 0.90, green: 0.32, blue: 0.30) : v >= 70 ? Color(red: 0.95, green: 0.63, blue: 0.23) : .claude
    }
}

func resetText(_ date: Date?) -> String {
    guard let date else { return "" }
    let secs = date.timeIntervalSinceNow
    if secs <= 0 { return "reset" }
    if secs >= 24 * 3600 {
        let f = DateFormatter()
        f.dateFormat = "EEE h a"
        return f.string(from: date)
    }
    let h = Int(secs) / 3600, m = (Int(secs) % 3600) / 60
    return h > 0 ? "in \(h)h \(m)m" : "in \(m)m"
}

// MARK: - Entry point

#if !SWITCHER_TESTS
@main
enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--diagnose-sync") { diagnoseSync(); return }
        if CommandLine.arguments.contains("--restore-claude-menu-bar") {
            do { try ClaudeMenuBar.restore(store: Paths.support) }
            catch { fputs("Could not restore Claude’s menu bar preference. Close Claude and retry.\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--check-desktops-closed") {
            let folders = (try? FileManager.default.contentsOfDirectory(at: DesktopStore.root, includingPropertiesForKeys: nil)) ?? []
            let profiles = folders.compactMap { url -> Profile? in
                guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
                return Profile(id: id, name: "Account")
            }
            if DesktopStore.anyRunning(profiles) {
                fputs("Quit all separate Claude desktops before deleting their data.\n", stderr)
                exit(1)
            }
            return
        }
        if let text = Bundle.main.object(forInfoDictionaryKey: "CSDesktopProfileID") as? String, let id = UUID(uuidString: text) {
            MainActor.assumeIsolated { DesktopShortcut.run(id) }; return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--apply-memory-sync"), i + 2 < CommandLine.arguments.count {
            memorySync(source: CommandLine.arguments[i + 1], target: CommandLine.arguments[i + 2], apply: true); return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--preview-memory-sync"), i + 2 < CommandLine.arguments.count {
            memorySync(source: CommandLine.arguments[i + 1], target: CommandLine.arguments[i + 2], apply: false); return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--preview-settings-sync"), i + 2 < CommandLine.arguments.count {
            previewSettingsSync(source: CommandLine.arguments[i + 1], target: CommandLine.arguments[i + 2]); return
        }
        if CommandLine.arguments.contains("--probe") { probe(); return }
        if CommandLine.arguments.contains("--restart-chrome") {
            // Test hook: quits and reopens Chrome the way a switch does, without touching any login.
            Task.detached {
                do { try await ChromeExtension.quit(); print("chrome quit ok") } catch { print("error: \(error.localizedDescription)") }
                ChromeExtension.reopen()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                exit(0)
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.contains("--chrome-profiles") {
            print("with extension: \(ChromeExtension.profiles().map(\.dir)); suggested: \(ChromeExtension.suggestedProfile() ?? "none")")
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--swap-extension"), i + 5 < CommandLine.arguments.count {
            // Test hook: --swap-extension <chrome-dir> <store-dir> <profile> <from-account> <to-account>
            switchLogEnabled = false
            let a = Array(CommandLine.arguments[(i + 1)...])
            let chrome = URL(fileURLWithPath: a[0])
            do {
                // Optional 6th argument: uuid=account,uuid=account maps Claude accounts, as a real switch does.
                let accounts = a.count > 5 ? Dictionary(uniqueKeysWithValues: a[5].split(separator: ",").map { pair -> (String, String) in
                    let kv = pair.split(separator: "="); return (String(kv[0]), String(kv[1])) }) : nil
                try ChromeExtension.swap(profile: a[2], from: a[3], to: a[4], accounts: accounts, chromeDir: chrome, store: URL(fileURLWithPath: a[1]))
                print("swapped; suggested profile: \(ChromeExtension.suggestedProfile(chromeDir: chrome) ?? "none")")
            } catch { print("error: \(error.localizedDescription)") }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--sync-sessions"), i + 2 < CommandLine.arguments.count {
            // Test hook: --sync-sessions <claude-data-dir> <store-dir>
            let base = URL(fileURLWithPath: CommandLine.arguments[i + 1]), store = URL(fileURLWithPath: CommandLine.arguments[i + 2])
            let tasks = CommandLine.arguments.contains("--scheduled-tasks")
            do { print(try SessionSync.sync(base: base, store: store, includeScheduledTasks: tasks).summary) } catch { print("error: \(error.localizedDescription)") }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            snapshot(to: CommandLine.arguments[i + 1]); return
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = DuoAppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        }
    }

    /// `ClaudeDuo --snapshot out.png [--dark]`: renders the menu panel from saved state (for design checks).
    static func snapshot(to path: String) {
        _ = NSApplication.shared
        NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
        MainActor.assumeIsolated {
            let model = AppModel(autoRefresh: false)
            model.isSnapshot = true
            model.lastRefresh = Date()
            if CommandLine.arguments.contains("--demo") { model.loadDemo() }
            if CommandLine.arguments.contains("--single-demo") {
                model.state.profiles = model.state.profiles.filter { $0.name == "Personal" }
                model.state.activeId = model.state.profiles.first?.id
            }
            if CommandLine.arguments.contains("--setup-demo") {
                model.isDemoOnly()
                model.permissions = [
                    PermissionCheck(name: "Claude Desktop data", purpose: "To save and restore each account’s login"),
                    PermissionCheck(name: "“Claude Safe Storage” in Keychain", purpose: "To check usage on every account. Choose Always Allow."),
                    PermissionCheck(name: "Chrome data", purpose: "To switch the Claude in Chrome extension",
                                    problem: "macOS blocked access. Allow Claude Duo under Privacy & Security, then try again."),
                ]
            }
            if CommandLine.arguments.contains("--parallel-demo") {
                model.state.settings.parallelDesktops = true
                for i in model.state.profiles.indices {
                    model.state.profiles[i].desktop = .suggested(name: model.state.profiles[i].name, index: i)
                }
                model.runningDesktops = Set(model.state.profiles.prefix(2).map(\.id))
            }
            let settingsPage = CommandLine.arguments.contains("--settings-demo") || CommandLine.arguments.contains("--menu-settings-demo")
            let view = PanelView(initialPage: settingsPage ? .settings : .accounts)
                .environmentObject(model)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, CommandLine.arguments.contains("--dark") ? .dark : .light)
            var content = AnyView(view)
            // ImageRenderer cannot draw AppKit-backed scroll views; inspect their content directly.
            if CommandLine.arguments.contains("--appearance-demo"), let id = model.state.profiles.first?.id {
                content = AnyView(DesktopSettingsView(model: model, id: id).background(Color(nsColor: .windowBackgroundColor)))
            }
            if CommandLine.arguments.contains("--helper") {
                content = AnyView(AccessHelperView().background(Color(nsColor: .windowBackgroundColor)))
            }
            let renderedContent = content.environment(\.colorScheme, CommandLine.arguments.contains("--dark") ? .dark : .light)
            if CommandLine.arguments.contains("--native-preview") {
                let hosting = NSHostingView(rootView: renderedContent)
                let size = hosting.fittingSize
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = hosting
                hosting.setFrameSize(size)
                hosting.layoutSubtreeIfNeeded()
                window.display()
                if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                    if let png = bitmap.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: path))
                        print("wrote native preview \(path)")
                    }
                }
                return
            }
            let r = ImageRenderer(content: renderedContent)
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("wrote \(path)")
            }
        }
    }

    /// `ClaudeDuo --probe`: prints usage for the login currently in Claude Desktop (no secrets printed).
    static func diagnoseSync() {
        Task.detached {
            var reports: [[String: Any]] = []
            do {
                let state = try JSONDecoder.app.decode(AppState.self, from: Data(contentsOf: Paths.state))
                for (index, profile) in state.profiles.enumerated() {
                    var row: [String: Any] = ["account": index + 1]
                    do {
                        guard let email = profile.email, let org = profile.orgId else { throw SettingsSyncError("Account metadata is incomplete.") }
                        let folder = state.settings.parallelDesktops ? DesktopStore.dataDirectory(profile.id)
                            : (profile.id == state.activeId ? Paths.claudeData : Paths.profiles.appendingPathComponent(profile.id.uuidString))
                        let login = try UsageClient.login(cookiesDB: folder.appendingPathComponent("Cookies"))
                        let api = try ClaudeSettingsClient(sessionKey: login.sessionKey, org: org, readOnly: true)
                        defer { api.close() }
                        for (label, selection) in [("identity", SyncSelection.identityOnly), ("preferences", SyncSelection(skills: false, plugins: false, preferences: true)), ("skills", SyncSelection(skills: true, plugins: false, preferences: false)), ("plugins", SyncSelection(skills: false, plugins: true, preferences: false))] {
                            do {
                                let inventory = try await SyncInventory.load(api, expectedEmail: email, selection: selection)
                                row[label] = ["ok": true, "skills": inventory.skills.count, "plugins": inventory.plugins.count, "preferences": inventory.preferences.count]
                                if label == "skills", let skill = inventory.skills.first(where: { $0.own }) {
                                    do { let archive = try await SettingsSyncPlan.archive(api, skill: skill); row["sample_skill_export"] = ["ok": true, "bytes": archive.count] }
                                    catch { row["sample_skill_export"] = ["ok": false, "error": error.localizedDescription] }
                                }
                            } catch { row[label] = ["ok": false, "error": error.localizedDescription] }
                        }
                        do {
                            let list = try await api.json("POST", "/api/organizations/\(org)/melange/list", value: .object([:]))
                            row["memory_list"] = ["ok": list["data"].array != nil, "entries": list["data"].array?.count ?? 0, "fields": Array(list.object?.keys ?? Dictionary<String, SyncJSON>().keys).sorted()] as [String: Any]
                        } catch { row["memory_list"] = ["ok": false, "error": error.localizedDescription] }
                        do {
                            let status = try await api.json("GET", "/api/organizations/\(org)/melange/import_external/status")
                            row["memory_import_status"] = ["ok": true, "status": String((status["status"].string ?? "unknown").prefix(40)), "fields": Array(status.object?.keys ?? Dictionary<String, SyncJSON>().keys).sorted()] as [String: Any]
                        } catch { row["memory_import_status"] = ["ok": false, "error": error.localizedDescription] }
                    } catch { row["error"] = error.localizedDescription }
                    reports.append(row)
                }
                let result: [String: Any] = ["read_only": true, "model_calls": 0, "accounts": reports]
                print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
                exit(0)
            } catch { print("Read-only diagnostics stopped: " + error.localizedDescription); exit(1) }
        }
        RunLoop.main.run()
    }

    static func previewSettingsSync(source: String, target: String) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let state = try JSONDecoder.app.decode(AppState.self, from: Data(contentsOf: Paths.state))
                guard let sourceID = UUID(uuidString: source), let targetID = UUID(uuidString: target), sourceID != targetID,
                      let from = state.profiles.first(where: { $0.id == sourceID }), let to = state.profiles.first(where: { $0.id == targetID }),
                      let fromEmail = from.email, let toEmail = to.email, from.orgId != nil, to.orgId != nil else {
                    throw SettingsSyncError("Choose two saved profile IDs with known email addresses and organizations.")
                }
                func client(_ profile: Profile) throws -> ClaudeSettingsClient {
                    let dir = state.settings.parallelDesktops ? DesktopStore.dataDirectory(profile.id)
                        : (profile.id == state.activeId ? Paths.claudeData : Paths.profiles.appendingPathComponent(profile.id.uuidString))
                    let login = try UsageClient.login(cookiesDB: dir.appendingPathComponent("Cookies"))
                    return try ClaudeSettingsClient(sessionKey: login.sessionKey, org: profile.orgId!, readOnly: true)
                }
                let fromAPI = try client(from), toAPI = try client(to)
                defer { fromAPI.close(); toAPI.close() }
                let plan = try await SettingsSyncPlan.build(sourceAPI: fromAPI, targetAPI: toAPI, sourceEmail: fromEmail, targetEmail: toEmail,
                                                           includeSkills: true, includePlugins: true, includePreferences: true)
                print("Read-only preview completed. \(plan.summary).")
                print("Source: \(plan.source.skills.filter(\.own).count) custom skills; \(plan.source.plugins.count) catalog plugins.")
                print("Destination: \(plan.target.skills.filter(\.own).count) custom skills; \(plan.target.plugins.count) catalog plugins.")
                for note in plan.notes { print(note) }
                print("No changes, credential exports or Claude prompts were made.")
            } catch { print("Preview stopped: \(error.localizedDescription)") }
            done.signal()
        }
        done.wait()
    }

    /// Diagnostics and explicit additive import; prints paths, never memory text or credentials.
    static func memorySync(source: String, target: String, apply: Bool) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let state = try JSONDecoder.app.decode(AppState.self, from: Data(contentsOf: Paths.state))
                guard let sourceID = UUID(uuidString: source), let targetID = UUID(uuidString: target), sourceID != targetID,
                      let from = state.profiles.first(where: { $0.id == sourceID }),
                      let to = state.profiles.first(where: { $0.id == targetID }),
                      let fromEmail = from.email, let toEmail = to.email,
                      let fromOrg = from.orgId, let toOrg = to.orgId else { throw SettingsSyncError("Choose two saved accounts.") }
                func client(_ profile: Profile, org: String, readOnly: Bool) throws -> ClaudeSettingsClient {
                    let dir = state.settings.parallelDesktops ? DesktopStore.dataDirectory(profile.id)
                        : (profile.id == state.activeId ? Paths.claudeData : Paths.profiles.appendingPathComponent(profile.id.uuidString))
                    let login = try UsageClient.login(cookiesDB: dir.appendingPathComponent("Cookies"))
                    return try ClaudeSettingsClient(sessionKey: login.sessionKey, org: org, readOnly: readOnly)
                }
                let sourceAPI = try client(from, org: fromOrg, readOnly: true)
                let targetAPI = try client(to, org: toOrg, readOnly: !apply)
                defer { sourceAPI.close(); targetAPI.close() }
                for (api, email) in [(sourceAPI, fromEmail), (targetAPI, toEmail)] {
                    let response = try await api.json("GET", "/api/account")
                    let account = response["account"].object == nil ? response : response["account"]
                    guard account["email_address"].string?.caseInsensitiveCompare(email) == .orderedSame else {
                        throw SettingsSyncError("A saved login belongs to a different account.")
                    }
                    let orgs = try await api.json("GET", "/api/organizations")
                    guard orgs.array?.contains(where: { $0["uuid"].string == api.org }) == true else {
                        throw SettingsSyncError("A saved organization does not belong to this login.")
                    }
                }
                let baseline = MemorySyncHistory.load(root: Paths.support, source: sourceID, target: targetID)
                let plan = try await MemorySyncPlan.build(sourceAPI: sourceAPI, targetAPI: targetAPI, baseline: baseline)
                print("From: \(fromEmail) (\(plan.source.entries.count) account memories)")
                print("To: \(toEmail) (\(plan.destination.entries.count) account memories)")
                print("Preview: \(plan.summary).")
                for entry in plan.candidates { print("Candidate path: \(entry.path)") }
                if apply {
                    let result = try await MemorySyncResult.apply(plan, sourceAPI: sourceAPI, targetAPI: targetAPI,
                                                                  backupRoot: Paths.support.appendingPathComponent("settings-sync-backups"),
                                                                pendingURL: MemorySyncHistory.pendingURL(root: Paths.support, source: sourceID, target: targetID))
                    try MemorySyncHistory.save(result.baseline, root: Paths.support, source: sourceID, target: targetID)
                    print(result.message)
                    if let folder = result.folder { print("Private backup: \(folder.path)") }
                } else {
                    print("Read-only. No memory text, credentials or Claude prompts printed or submitted.")
                }
            } catch { print("Memory preview stopped: \(error.localizedDescription)") }
            done.signal()
        }
        done.wait()
    }

    /// `ClaudeDuo --probe`: prints usage for the login currently in Claude Desktop (no secrets printed).
    static func probe() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let r = try await UsageClient.fetch(cookiesDB: Paths.claudeData.appendingPathComponent("Cookies"),
                                                    knownOrg: nil, wantEmail: true)
                print("account: \(r.email ?? "?")  org: \(r.orgId)")
                print("5h: \(r.usage.fiveHour.map { String(format: "%.0f%%", $0) } ?? "n/a")  \(resetText(r.usage.fiveHourResets))")
                print("7d: \(r.usage.sevenDay.map { String(format: "%.0f%%", $0) } ?? "n/a")  \(resetText(r.usage.sevenDayResets))")
            } catch {
                print("error: \(error.localizedDescription)")
            }
            done.signal()
        }
        done.wait()
    }
}

#endif
