import Foundation
import CryptoKit

// Manual, one-way account configuration sync. This client deliberately has no chat,
// memory, project, connector, billing, authentication-write or deletion endpoints.
// Claude's web endpoints are undocumented: validate schemas and read writes back.

struct SettingsSyncError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SyncHTTPError: LocalizedError {
    let status: Int
    let method: String
    let route: String
    var errorDescription: String? {
        let advice = status == 401 ? "Sign into this account again."
            : status == 403 ? "The account or organization has not allowed this operation."
            : status == 404 ? "This item is unavailable to this account."
            : status == 429 ? "Claude is rate limiting requests; wait before retrying."
            : status == 400 ? "Claude rejected the request or file; nothing at this step is verified as copied."
            : "Try again after checking Claude’s availability."
        return "Claude refused \(method) \(route) (HTTP \(status)). \(advice)"
    }
}

struct SyncRunFailure: LocalizedError {
    let message: String
    let folder: URL
    var errorDescription: String? { message }
}

struct SyncSelection: Equatable {
    var skills: Bool
    var plugins: Bool
    var preferences: Bool
    static let all = SyncSelection(skills: true, plugins: true, preferences: true)
    static let identityOnly = SyncSelection(skills: false, plugins: false, preferences: false)
}

enum SyncJSON: Codable, Equatable {
    case object([String: SyncJSON]), array([SyncJSON]), string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: SyncJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([SyncJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var object: [String: SyncJSON]? { if case .object(let v) = self { return v }; return nil }
    var array: [SyncJSON]? { if case .array(let v) = self { return v }; return nil }
    var string: String? { if case .string(let v) = self { return v }; return nil }
    var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
    subscript(_ key: String) -> SyncJSON { object?[key] ?? .null }
    static func data(_ value: SyncJSON) throws -> Data { try JSONEncoder().encode(value) }
}

enum SyncPolicy {
    // Explicitly mapped ordinary account preferences; unknown new settings stay untouched.
    // Permission, privacy, network, memory and account identity settings are excluded.
    static let preferenceLabels = [
        "chat_font": "Response font",
        "voice_preference": "Voice",
        "voice_speed": "Voice speed",
        "enabled_connector_suggestions": "Suggest connectors",
        "enabled_model_auto_fallback": "Switch models when flagged",
        "ccr_branch_prefix": "Code branch prefix",
        "ccr_auto_archive_on_pr_close": "Archive Code sessions when PRs close"
    ]
    static func preferences(_ value: SyncJSON) -> [String: SyncJSON] {
        (value.object ?? [:]).filter { preferenceLabels[$0.key] != nil && !$0.value.isContainer }
    }
    static func notifications(_ value: SyncJSON) -> [String: SyncJSON] {
        var result: [String: SyncJSON] = [:]
        for (feature, row) in value["preferences"]["feature_preference"].object ?? [:] {
            // Only preferences, never push subscriptions, devices or reachability identifiers.
            let fields = (row.object ?? [:]).filter {
                ["enable_push", "enable_email"].contains($0.key) && $0.value.bool != nil
            }
            if !fields.isEmpty { result[feature] = .object(fields) }
        }
        return result
    }
    static func component(_ value: String) throws -> String {
        guard !value.isEmpty, value.count < 256,
              value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).contains($0) }),
              value != ".", value != ".." else { throw SettingsSyncError("Unexpected account item identifier. Nothing was written.") }
        return value
    }
    static func permits(_ method: String, _ path: String, org: String) -> Bool {
        guard path.hasPrefix("/api/"), !path.contains(".."), !path.contains("%"), !path.contains("\\"), !path.contains("#") else { return false }
        let route = path.components(separatedBy: "?")[0]
        if method == "GET", ["/api/account", "/api/account_profile", "/api/organizations"].contains(route) { return true }
        if method == "PATCH", route == "/api/account/settings" { return true }
        if method == "PUT", route == "/api/account_profile" { return true }
        let base = "/api/organizations/\(org)"
        if method == "GET", ["\(base)/skills/list-skills", "\(base)/skills/download-dot-skill-file", "\(base)/plugins/list-plugins", "\(base)/notification/preferences"].contains(route) { return true }
        if method == "PATCH", route == "\(base)/notification/preferences" { return true }
        if method == "POST", ["\(base)/melange/list", "\(base)/melange/read", "\(base)/melange/import_external"].contains(route) { return true }
        if method == "GET", route == "\(base)/melange/import_external/status" { return true }
        if method == "POST", ["\(base)/skills/enable-skill", "\(base)/skills/disable-skill", "\(base)/marketplaces/own-uploads/plugins/account-upload"].contains(route) { return true }
        let prefix = "\(base)/plugins/"
        if route.hasPrefix(prefix) {
            let tail = String(route.dropFirst(prefix.count)).split(separator: "/").map(String.init)
            if method == "GET", tail.count == 1, (try? component(tail[0])) != nil { return true }
            if method == "PUT", tail.count == 2, tail[1] == "enabled", (try? component(tail[0])) != nil { return true }
        }
        return false
    }
}

private extension SyncJSON {
    var isContainer: Bool { if object != nil || array != nil { return true }; return false }
}

protocol SettingsSyncTransport: AnyObject {
    var org: String { get }
    func request(_ method: String, _ path: String, body: Data?, contentType: String?) async throws -> Data
}

extension SettingsSyncTransport {
    func json(_ method: String, _ path: String, value: SyncJSON? = nil) async throws -> SyncJSON {
        let body = try value.map(SyncJSON.data)
        let data = try await request(method, path, body: body, contentType: body == nil ? nil : "application/json")
        guard let result = try? JSONDecoder().decode(SyncJSON.self, from: data) else {
            throw SettingsSyncError("Claude returned an unexpected response. No chat request was sent.")
        }
        return result
    }
}

// Session cookies stay in memory and are sent only to claude.ai. Redirects are
// refused, HTTP errors never include response bodies, and no credentials are logged.
final class ClaudeSettingsClient: NSObject, SettingsSyncTransport, URLSessionTaskDelegate {
    let org: String
    private let sessionKey: String
    private let readOnly: Bool
    private var session: URLSession!
    init(sessionKey: String, org: String, readOnly: Bool) throws {
        self.org = try SyncPolicy.component(org)
        self.sessionKey = sessionKey
        self.readOnly = readOnly
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }
    func close() { session.invalidateAndCancel() }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func request(_ method: String, _ path: String, body: Data?, contentType: String?) async throws -> Data {
        try Task.checkCancellation()
        let readRequest = method == "GET" || (method == "POST" && ["/api/organizations/\(org)/melange/list", "/api/organizations/\(org)/melange/read"].contains(path))
        guard (!readOnly || readRequest), SyncPolicy.permits(method, path, org: org),
              let url = URL(string: "https://claude.ai" + path), url.host == "claude.ai" else {
            throw SettingsSyncError("The sync blocked an unsupported request.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.setValue("sessionKey=\(sessionKey)", forHTTPHeaderField: "Cookie")
        req.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        req.setValue("https://claude.ai/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("web_claude_ai", forHTTPHeaderField: "anthropic-client-platform")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: req)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 400, path.contains("/skills/download-dot-skill-file"),
               let response = try? JSONDecoder().decode(SyncJSON.self, from: data), let message = response["error"]["message"].string {
                let safe = String(message.replacingOccurrences(of: sessionKey, with: "[credential]").prefix(350))
                throw SettingsSyncError("Skill download validation failed: \(safe)")
            }
            let route = path.components(separatedBy: "?")[0].replacingOccurrences(of: org, with: "{organization}")
            throw SyncHTTPError(status: status, method: method, route: route)
        }
        guard data.count <= 32 * 1024 * 1024 else { throw SettingsSyncError("A configuration download exceeded the 32 MB limit.") }
        return data
    }
}

struct SyncSkill: Codable, Equatable {
    let id: String
    let name: String
    let creator: String
    let partition: String
    let enabled: Bool
    let backingPlugin: String?
    let shared: Bool
    let updatedAt: String?
    init(_ json: SyncJSON) throws {
        guard let id = json["id"].string, let name = json["name"].string,
              let creator = json["creator_type"].string, let partition = json["partition_by"].string,
              let enabled = json["enabled"].bool else { throw SettingsSyncError("Claude changed its skill-list format; sync stopped.") }
        self.id = try SyncPolicy.component(id); self.name = name; self.creator = creator; self.partition = partition
        self.enabled = enabled; backingPlugin = json["backing_plugin_id"].string; shared = json["is_shared"].bool ?? false
        updatedAt = json["updated_at"].string
    }
    var own: Bool { creator == "user" && partition == "account" && !shared }
    var key: String { "\(creator)|\(partition)|\(name.lowercased())" }
}

struct SyncPlugin: Codable, Equatable {
    let id: String
    let name: String
    let enabled: Bool
    let presentsAs: String?
    init(_ json: SyncJSON) throws {
        guard let id = json["id"].string, let name = json["name"].string,
              let enabled = json["enabled"].bool else { throw SettingsSyncError("Claude changed its plugin-list format; sync stopped.") }
        self.id = try SyncPolicy.component(id); self.name = name; self.enabled = enabled; presentsAs = json["presents_as"].string
    }
}

struct SyncInventory: Codable {
    let email: String
    let accountID: String
    let preferences: [String: SyncJSON]
    let notifications: [String: SyncJSON]
    let workFunction: SyncJSON?
    let skills: [SyncSkill]
    let plugins: [SyncPlugin]
    static func load(_ api: SettingsSyncTransport, expectedEmail: String, selection: SyncSelection = .all) async throws -> SyncInventory {
        let response = try await api.json("GET", "/api/account")
        let account = response["account"].object == nil ? response : response["account"]
        guard let email = account["email_address"].string, let uuid = account["uuid"].string,
              email.caseInsensitiveCompare(expectedEmail) == .orderedSame else {
            throw SettingsSyncError("The saved login belongs to a different account. Sync stopped before writing anything.")
        }
        let orgs = try await api.json("GET", "/api/organizations")
        guard let organizations = orgs.array, organizations.contains(where: { $0["uuid"].string == api.org }) else {
            throw SettingsSyncError("The saved organization does not belong to this login. Sync stopped.")
        }
        let profile = selection.preferences ? try await api.json("GET", "/api/account_profile") : .object([:])
        let notifications = selection.preferences ? try await api.json("GET", "/api/organizations/\(api.org)/notification/preferences") : .object([:])
        var skills: [SyncSkill] = []
        if selection.skills {
            let skillList = try await api.json("GET", "/api/organizations/\(api.org)/skills/list-skills")
            guard let rows = skillList["skills"].array else { throw SettingsSyncError("Claude returned no skill inventory; sync stopped.") }
            skills = try rows.map(SyncSkill.init)
        }
        let duplicateKeys = Dictionary(grouping: skills.filter { !$0.shared }, by: \.key).values.contains { $0.count > 1 }
        guard !duplicateKeys else { throw SettingsSyncError("More than one skill has the same name and owner type. Resolve that conflict before syncing.") }
        var plugins: [SyncPlugin] = []
        var offset = 0
        while selection.plugins {
            let page = try await api.json("GET", "/api/organizations/\(api.org)/plugins/list-plugins?enabled_only=true&limit=100&offset=\(offset)")
            guard let rows = page["plugins"].array, let hasMore = page["has_more"].bool else { throw SettingsSyncError("Claude changed its plugin pagination format; sync stopped.") }
            plugins += try rows.map(SyncPlugin.init)
            if !hasMore { break }
            offset += rows.count
            guard !rows.isEmpty, offset < 2000 else { throw SettingsSyncError("The plugin list was incomplete; sync stopped.") }
        }
        let wrappedOwnSkills = Set(skills.filter(\.own).compactMap(\.backingPlugin))
        plugins.removeAll { wrappedOwnSkills.contains($0.id) || $0.presentsAs == "skill" }
        let work = profile["work_function"]
        return SyncInventory(email: email, accountID: uuid, preferences: selection.preferences ? SyncPolicy.preferences(account["settings"]) : [:],
                             notifications: SyncPolicy.notifications(notifications), workFunction: work.string == nil ? nil : work,
                             skills: skills.sorted { $0.id < $1.id }, plugins: plugins.sorted { $0.id < $1.id })
    }
}

struct SyncSkillCopy {
    let source: SyncSkill
    let target: SyncSkill?
    let sourceArchive: Data?
    let targetArchive: Data?
    let replaceContent: Bool
}

struct SettingsSyncPlan {
    let source: SyncInventory
    let target: SyncInventory
    let preferences: [String: SyncJSON]
    let notifications: [String: SyncJSON]
    let workFunction: SyncJSON?
    let skills: [SyncSkillCopy]
    let plugins: [SyncPlugin]
    let notes: [String]
    var selection = SyncSelection.all
    var changes: Int { preferences.count + notifications.count + (workFunction == nil ? 0 : 1) + skills.count + plugins.count }
    var skippedCount: Int { notes.filter { $0.hasPrefix("Not copied:") }.count }
    var summary: String {
        "\(preferences.count + notifications.count + (workFunction == nil ? 0 : 1)) preference changes · \(skills.count) skill changes · \(plugins.count) plugin changes" + (skippedCount == 0 ? "" : " · \(skippedCount) not copied")
    }
    static func build(sourceAPI: SettingsSyncTransport, targetAPI: SettingsSyncTransport, sourceEmail: String, targetEmail: String,
                      includeSkills: Bool, includePlugins: Bool, includePreferences: Bool, previouslySyncedPlugins: [SyncPlugin] = []) async throws -> SettingsSyncPlan {
        guard sourceEmail.caseInsensitiveCompare(targetEmail) != .orderedSame else { throw SettingsSyncError("Choose two different accounts.") }
        let selection = SyncSelection(skills: includeSkills, plugins: includePlugins, preferences: includePreferences)
        let source = try await SyncInventory.load(sourceAPI, expectedEmail: sourceEmail, selection: selection)
        let target = try await SyncInventory.load(targetAPI, expectedEmail: targetEmail, selection: selection)
        guard source.accountID != target.accountID else { throw SettingsSyncError("Both saved logins point to the same account; sync stopped.") }
        var skillChanges: [SyncSkillCopy] = []
        var notes = ["One-way sync. Destination-only skills and plugins are kept.",
                     "Local app appearance/shortcuts, privacy, network and computer permissions, connectors, billing and identity are not copied.",
                     "Enabled catalog plugins are copied. Turning off a previously synced plugin also turns it off here on the next sync; unrelated destination plugins stay.",
                     "Private/unavailable plugins are reported. Catalog versions follow what Claude makes available."]
        if includeSkills {
            for skill in source.skills where skill.shared {
                notes.append("Not copied: shared skill \(skill.name); install it through its authorized sharing flow.")
            }
            for skill in source.skills where !skill.shared {
                try Task.checkCancellation()
                let matching = target.skills.first { !$0.shared && $0.key == skill.key }
                if skill.own {
                    let data = try await archive(sourceAPI, skill: skill)
                    let before = try await matching.mapAsync { try await archive(targetAPI, skill: $0) }
                    let changed = try before.map { try SkillArchive.fingerprint($0) != SkillArchive.fingerprint(data) } ?? true
                    if changed || matching?.enabled != skill.enabled {
                        skillChanges.append(SyncSkillCopy(source: skill, target: matching, sourceArchive: data, targetArchive: before, replaceContent: changed))
                    }
                } else if skill.creator == "anthropic", let matching, matching.enabled != skill.enabled {
                    // Plugin-supplied skills follow their plugin; do not individually toggle the entire bundle.
                    let standaloneSource = skill.backingPlugin.map { id in source.skills.filter { $0.backingPlugin == id }.count == 1 } ?? true
                    let standaloneTarget = matching.backingPlugin.map { id in target.skills.filter { $0.backingPlugin == id }.count == 1 } ?? true
                    if standaloneSource && standaloneTarget {
                        skillChanges.append(SyncSkillCopy(source: skill, target: matching, sourceArchive: nil, targetArchive: nil, replaceContent: false))
                    }
                } else if skill.creator == "anthropic", matching == nil, skill.backingPlugin == nil {
                    notes.append("Not copied: built-in skill \(skill.name) is unavailable in the destination.")
                } else if skill.creator == "user" && !skill.own {
                    notes.append("Not copied: organization/shared skill \(skill.name).")
                }
            }
        }
        let prefs = includePreferences ? source.preferences.filter { target.preferences[$0.key] != $0.value } : [:]
        let notifications = includePreferences ? source.notifications.filter { target.notifications[$0.key] != $0.value } : [:]
        let work = includePreferences && source.workFunction != target.workFunction ? source.workFunction : nil
        var plugins = includePlugins ? source.plugins.filter { item in
            if target.plugins.contains(where: { $0.id == item.id }) { return false }
            if target.plugins.contains(where: { $0.name == item.name }) {
                notes.append("Not copied: a different destination plugin is also named \(item.name).")
                return false
            }
            return true
        } : []
        if includePlugins {
            for old in previouslySyncedPlugins where !source.plugins.contains(where: { $0.id == old.id }) && target.plugins.contains(where: { $0.id == old.id }) {
                plugins.append(try SyncPlugin(.object(["id": .string(old.id), "name": .string(old.name), "enabled": .bool(false)])))
            }
        }
        // Validate availability before any write. Private source IDs are not portable catalog IDs.
        var availablePlugins: [SyncPlugin] = []
        for plugin in plugins {
            do {
                let detail = try await targetAPI.json("GET", "/api/organizations/\(targetAPI.org)/plugins/\(plugin.id)")
                guard detail["name"].string == plugin.name else {
                    notes.append("Not copied: plugin \(plugin.name) is private, unavailable, or has a different identity in the destination.")
                    continue
                }
                availablePlugins.append(plugin)
            } catch let error as SyncHTTPError where error.status == 403 || error.status == 404 {
                notes.append("Not copied: plugin \(plugin.name) is unavailable to the destination (HTTP \(error.status)). Export/share/install it through Claude if allowed.")
            }
        }
        return SettingsSyncPlan(source: source, target: target, preferences: prefs, notifications: notifications, workFunction: work,
                                skills: skillChanges, plugins: availablePlugins, notes: notes, selection: selection)
    }
    static func archive(_ api: SettingsSyncTransport, skill: SyncSkill) async throws -> Data {
        let id = try SyncPolicy.component(skill.id)
        let data = try await api.request("GET", "/api/organizations/\(api.org)/skills/download-dot-skill-file?skill_id=\(id)&include_blocked=false&trigger=view", body: nil, contentType: nil)
        _ = try SkillArchive.fingerprint(data)
        return data
    }
}

private extension Optional {
    func mapAsync<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else { return nil }; return try await transform(value)
    }
}

// Compare archive contents instead of ZIP timestamps. Nothing in an archive is run
// or extracted. Limit the uncompressed output and reject paths that unzip treats as patterns.
enum SkillArchive {
    static func fingerprint(_ data: Data) throws -> String {
        guard data.count <= 32 * 1024 * 1024, data.starts(with: [0x50, 0x4b]) else { throw SettingsSyncError("A skill download was not a supported ZIP/.skill file.") }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("cs-skill-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("skill.zip")
        try data.write(to: file); try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let listing = try command(["-Z1", file.path], limit: 256 * 1024)
        guard let text = String(data: listing, encoding: .utf8) else { throw SettingsSyncError("Unsupported skill archive filenames.") }
        let names = text.split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/") }.sorted()
        guard !names.isEmpty, names.count <= 512, Set(names).count == names.count else { throw SettingsSyncError("Unsupported skill archive layout.") }
        var hash = SHA256()
        var total = 0
        for name in names {
            guard !name.hasPrefix("/"), !name.hasPrefix("-"), !name.contains("\\"), !name.contains(where: { "*?[]".contains($0) }),
                  !name.split(separator: "/").contains("..") else { throw SettingsSyncError("Unsafe skill archive filename; sync stopped.") }
            let content = try command(["-p", file.path, name], limit: 32 * 1024 * 1024 - total)
            total += content.count
            hash.update(data: Data("\(name.utf8.count):\(name)\(content.count):".utf8)); hash.update(data: content)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func command(_ args: [String], limit: Int) throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); process.arguments = args
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        var data = Data()
        while true {
            let part = output.fileHandleForReading.readData(ofLength: 65536)
            if part.isEmpty { break }
            data.append(part)
            if data.count > limit { process.terminate(); process.waitUntilExit(); throw SettingsSyncError("Skill archive exceeds the uncompressed size limit.") }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SettingsSyncError("The skill archive could not be verified.") }
        return data
    }
}

struct SettingsSyncReport: Codable {
    var source: String
    var destination: String
    var date = Date()
    var completed: [String] = []
    var failed: [String] = []
    var notes: [String] = []
    var backupPath: String
    var summary: String {
        let skipped = notes.filter { $0.hasPrefix("Not copied:") }.count
        let result = failed.isEmpty ? "Verified \(completed.count) changes" : "Partial sync: \(completed.count) verified, \(failed.count) need attention"
        return result + (skipped == 0 ? "" : " · \(skipped) unavailable/conflicting items not copied")
    }
}

enum SettingsSyncRunner {
    static func apply(_ plan: SettingsSyncPlan, api: SettingsSyncTransport, backupRoot: URL,
                      progress: @escaping (String) async -> Void) async throws -> SettingsSyncReport {
        // Recheck the account and destination inventory before the first write. A
        // stale preview must never overwrite changes made while the window was open.
        let fresh = try await SyncInventory.load(api, expectedEmail: plan.target.email, selection: plan.selection)
        guard fresh.accountID == plan.target.accountID,
              fresh.preferences == plan.target.preferences, fresh.notifications == plan.target.notifications,
              fresh.workFunction == plan.target.workFunction, fresh.skills == plan.target.skills, fresh.plugins == plan.target.plugins else {
            throw SettingsSyncError("The destination changed after the preview. Review the sync again before applying it.")
        }
        let folder = backupRoot.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupRoot.path)
        try save(plan.target, at: folder.appendingPathComponent("destination-before.json"))
        for (index, item) in plan.skills.enumerated() {
            if let data = item.targetArchive { try privateWrite(data, to: folder.appendingPathComponent("skill-\(index)-before.skill")) }
            if let data = item.sourceArchive { try privateWrite(data, to: folder.appendingPathComponent("skill-\(index)-source.skill")) }
        }
        var report = SettingsSyncReport(source: plan.source.email, destination: plan.target.email, notes: plan.notes, backupPath: folder.path)
        let reportURL = folder.appendingPathComponent("report.json")
        try save(report, at: reportURL)
        // Every write is journaled; errors stop the run so a retry can rebuild a new plan.
        func step(_ label: String, _ body: () async throws -> Void) async throws {
            await progress(label)
            do { try Task.checkCancellation(); try await body(); report.completed.append(label); try save(report, at: reportURL) }
            catch {
                report.failed.append("\(label): \(error.localizedDescription)")
                try? save(report, at: reportURL)
                throw SyncRunFailure(message: "Sync stopped at: \(label). Earlier verified changes are kept. \(error.localizedDescription)", folder: folder)
            }
        }
        if !plan.preferences.isEmpty {
            try await step("Account preferences") {
                _ = try await api.json("PATCH", "/api/account/settings", value: .object(plan.preferences))
                let result = try await api.json("GET", "/api/account")
                let account = result["account"].object == nil ? result : result["account"]
                guard plan.preferences.allSatisfy({ account["settings"][$0.key] == $0.value }) else { throw SettingsSyncError("Preferences did not read back as requested.") }
            }
        }
        if let work = plan.workFunction {
            try await step("Work category") {
                _ = try await api.json("PUT", "/api/account_profile", value: .object(["work_function": work]))
                guard try await api.json("GET", "/api/account_profile")["work_function"] == work else { throw SettingsSyncError("Work category did not read back.") }
            }
        }
        if !plan.notifications.isEmpty {
            try await step("Notification preferences") {
                _ = try await api.json("PATCH", "/api/organizations/\(api.org)/notification/preferences", value: .object(["preferences": .object(["feature_preference": .object(plan.notifications)])]))
                let result = try await api.json("GET", "/api/organizations/\(api.org)/notification/preferences")
                let readback = SyncPolicy.notifications(result)
                guard plan.notifications.allSatisfy({ feature, expected in
                    (expected.object ?? [:]).allSatisfy { readback[feature]?[$0.key] == $0.value }
                }) else { throw SettingsSyncError("Notifications did not read back.") }
            }
        }
        for item in plan.skills {
            try await step("Skill: \(item.source.name)") {
                var target = item.target
                if item.replaceContent, let archive = item.sourceArchive {
                    if let target, let before = item.targetArchive {
                        let current = try await SettingsSyncPlan.archive(api, skill: target)
                        guard try SkillArchive.fingerprint(current) == SkillArchive.fingerprint(before) else {
                            throw SettingsSyncError("The destination skill changed since the preview. Review it again.")
                        }
                    }
                    // A single-skill upload can replace only a single-skill own upload,
                    // never a skill living inside a multi-skill plugin.
                    var query = "overwrite=\(target == nil ? "false" : "true")&auto_enable=if_contained"
                    if let target {
                        guard let plugin = target.backingPlugin else { throw SettingsSyncError("This older skill needs a manual update; no replacement was attempted.") }
                        let detail = try await api.json("GET", "/api/organizations/\(api.org)/plugins/\(try SyncPolicy.component(plugin))")
                        guard let skills = detail["skills"].array, skills.count == 1 else { throw SettingsSyncError("This skill belongs to a larger plugin; update that plugin separately.") }
                        query += "&expected_plugin_id=\(try SyncPolicy.component(plugin))&carry_forward=true"
                    }
                    let boundary = "ClaudeDuo-\(UUID().uuidString)"
                    var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"skill.skill\"\r\nContent-Type: application/zip\r\n\r\n".utf8)
                    body.append(archive); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
                    _ = try await api.request("POST", "/api/organizations/\(api.org)/marketplaces/own-uploads/plugins/account-upload?\(query)", body: body, contentType: "multipart/form-data; boundary=\(boundary)")
                    target = try await findSkill(api, key: item.source.key)
                }
                guard let target else { throw SettingsSyncError("The destination skill was not found after upload.") }
                if target.enabled != item.source.enabled { try await toggleSkill(api, target, enabled: item.source.enabled) }
                guard let readback = try await findSkill(api, key: item.source.key), readback.enabled == item.source.enabled else { throw SettingsSyncError("The skill's enabled state did not read back.") }
                if let archive = item.sourceArchive {
                    let saved = try await SettingsSyncPlan.archive(api, skill: readback)
                    guard try SkillArchive.fingerprint(saved) == SkillArchive.fingerprint(archive) else { throw SettingsSyncError("The uploaded skill content did not match the source.") }
                }
            }
        }
        for plugin in plan.plugins {
            try await step("Plugin: \(plugin.name)") {
                let id = try SyncPolicy.component(plugin.id)
                let detail = try await api.json("GET", "/api/organizations/\(api.org)/plugins/\(id)")
                guard detail["name"].string == plugin.name else { throw SettingsSyncError("This plugin is private or unavailable to the destination account.") }
                _ = try await api.json("PUT", "/api/organizations/\(api.org)/plugins/\(id)/enabled", value: .object(["enabled": .bool(plugin.enabled), "install_source": .string("list_switch"), "product_surface": .string("claude-web")]))
                let saved = try await api.json("GET", "/api/organizations/\(api.org)/plugins/\(id)")
                guard saved["enabled"].bool == plugin.enabled else { throw SettingsSyncError("Plugin enabled state did not read back.") }
            }
        }
        return report
    }
    private static func findSkill(_ api: SettingsSyncTransport, key: String) async throws -> SyncSkill? {
        let response = try await api.json("GET", "/api/organizations/\(api.org)/skills/list-skills")
        guard let rows = response["skills"].array else { throw SettingsSyncError("Skill read-back was incomplete.") }
        return try rows.map(SyncSkill.init).first { $0.key == key && !$0.shared }
    }
    private static func toggleSkill(_ api: SettingsSyncTransport, _ skill: SyncSkill, enabled: Bool) async throws {
        if let plugin = skill.backingPlugin {
            _ = try await api.json("PUT", "/api/organizations/\(api.org)/plugins/\(try SyncPolicy.component(plugin))/enabled", value: .object(["enabled": .bool(enabled), "install_source": .string("skill_switch"), "product_surface": .string("claude-web")]))
        } else {
            _ = try await api.json("POST", "/api/organizations/\(api.org)/skills/\(enabled ? "enable-skill" : "disable-skill")", value: .object(["skill_id": .string(skill.id)]))
        }
    }
    static func save<T: Encodable>(_ value: T, at url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try privateWrite(encoder.encode(value), to: url)
    }
    private static func privateWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}


enum SyncDiagnostics {
    static func save(_ error: Error, operation: String, root: URL) -> URL? {
        let folder = root.appendingPathComponent("sync-diagnostics/" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let safe = error.localizedDescription
                .replacingOccurrences(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+"#, with: "[account]", options: .regularExpression)
                .replacingOccurrences(of: #"sessionKey=[^\s;]+"#, with: "sessionKey=[redacted]", options: .regularExpression)
                .replacingOccurrences(of: #"sk-ant-[A-Za-z0-9_-]+"#, with: "[redacted]", options: .regularExpression)
            let report: [String: String] = ["operation": operation, "error": String(safe.prefix(8000)), "date": ISO8601DateFormatter().string(from: Date()), "note": "No session credentials or response bodies are included. Account backups remain private."]
            try SettingsSyncRunner.save(report, at: folder.appendingPathComponent("error.json"))
            return folder
        } catch { return nil }
    }
}
