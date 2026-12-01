import Foundation
import Darwin

private final class PreferenceLock {
    private let descriptor: Int32
    init(store: URL) throws {
        descriptor = Darwin.open(store.appendingPathComponent("menu-bar-preferences.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw AppError("Could not protect the menu bar preference update.") }
        for _ in 0..<20 {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return }
            usleep(10_000)
        }
        close(descriptor)
        throw AppError("Another account is updating its menu bar preference. Try again shortly.")
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

/// Uses Claude's own preferences.menuBarEnabled setting. No app patching or UI injection.
/// Claude caches this preference, so an already running instance may need to restart.
struct ClaudeMenuBarRecord: Codable {
    var previousValue: Bool?
    var lastWrittenValue: Bool
}

enum ClaudeMenuBar {
    static let key = "menuBarEnabled"
    static func preferenceFile(data: URL) -> URL { data.appendingPathComponent("claude_desktop_config.json") }

    static func setHidden(_ hidden: Bool, files: [URL], store: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try PreferenceLock(store: store)
        defer { withExtendedLifetime(lock) {} }
        let registry = store.appendingPathComponent("menu-bar-preferences.json")
        var records: [String: ClaudeMenuBarRecord] = [:]
        if fm.fileExists(atPath: registry.path) { records = try JSONDecoder().decode([String: ClaudeMenuBarRecord].self, from: Data(contentsOf: registry)) }
        for file in files {
            let exists = fm.fileExists(atPath: file.path)
            let before = exists ? try Data(contentsOf: file) : nil
            var json = try object(before)
            if let value = json["preferences"], !(value is [String: Any]) { throw AppError("Claude’s preferences are unreadable; the file was kept unchanged.") }
            var preferences = json["preferences"] as? [String: Any] ?? [:]
            let old = preferences[key]
            if let old, !(old is Bool) { throw AppError("Claude’s menu bar preference has an unexpected format.") }
            let desired = !hidden
            if records[file.path] == nil {
                // Persist ownership before changing the file, so a crash can still be restored.
                records[file.path] = ClaudeMenuBarRecord(previousValue: old as? Bool, lastWrittenValue: desired)
                if let before {
                    let backupDir = store.appendingPathComponent("menu-bar-backups")
                    try fm.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let backup = backupDir.appendingPathComponent(UUID().uuidString + ".json")
                    try before.write(to: backup, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                }
            }
            records[file.path]?.lastWrittenValue = desired
            try save(records, to: registry)
            if old as? Bool == desired { continue }
            preferences[key] = desired; json["preferences"] = preferences
            guard (try? Data(contentsOf: file)) == before else { throw AppError("Claude changed its preferences. Try the menu bar setting again.") }
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let permissions = exists ? (try fm.attributesOfItem(atPath: file.path)[.posixPermissions]) : 0o600
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: permissions ?? 0o600], ofItemAtPath: file.path)
        }
    }

    static func restore(store: URL) throws {
        let fm = FileManager.default, registry = store.appendingPathComponent("menu-bar-preferences.json")
        guard fm.fileExists(atPath: registry.path) else { return }
        let lock = try PreferenceLock(store: store)
        defer { withExtendedLifetime(lock) {} }
        let records = try JSONDecoder().decode([String: ClaudeMenuBarRecord].self, from: Data(contentsOf: registry))
        for (path, record) in records {
            let file = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: path) else { continue }
            let before = try Data(contentsOf: file)
            var json = try object(before), prefs = json["preferences"] as? [String: Any] ?? [:]
            // Respect a subsequent change made by the user in Claude itself.
            guard prefs[key] as? Bool == record.lastWrittenValue else { continue }
            if let original = record.previousValue { prefs[key] = original } else { prefs.removeValue(forKey: key) }
            json["preferences"] = prefs
            guard try Data(contentsOf: file) == before else { throw AppError("Claude changed its preferences; close it and retry restoration.") }
            let mode = try fm.attributesOfItem(atPath: path)[.posixPermissions] ?? 0o600
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
        try fm.removeItem(at: registry)
    }
    private static func object(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppError("Claude’s preferences were kept unchanged because the file is unreadable.") }
        return result
    }
    private static func save(_ records: [String: ClaudeMenuBarRecord], to file: URL) throws {
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

@MainActor extension AppModel {
    func applyClaudeMenuBarPreference(_ hidden: Bool? = nil) {
        guard !isSnapshot else { return }
        let desired = hidden ?? state.settings.hideClaudeMenuBar
        var files = [ClaudeMenuBar.preferenceFile(data: Paths.claudeData)]
        files += state.profiles.map { DesktopStore.dataDirectory($0.id) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { ClaudeMenuBar.preferenceFile(data: $0) }
        do {
            try ClaudeMenuBar.setHidden(desired, files: files, store: Paths.support)
            if let hidden { state.settings.hideClaudeMenuBar = hidden }
            claudeMenuBarStatus = "Applies when Claude next opens."
        } catch { claudeMenuBarStatus = error.localizedDescription }
    }
    func promptRestartClaudeForMenuBar() {
        guard !state.settings.parallelDesktops, busy == nil,
              confirm("Restart Claude?", "This applies its menu bar preference. Running Claude tasks will be interrupted. Finish or save them first.", ok: "Restart Claude") else { return }
        Task {
            await perform("Restarting Claude…") {
                try await ClaudeDesktop.quit()
                self.applyClaudeMenuBarPreference()
                ClaudeDesktop.launch()
            }
        }
    }
}
