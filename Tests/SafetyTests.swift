import Foundation

// 0.5.2 safety fixes: session sync never trusts an unreadable folder; backups are checked and private.
@main
enum SafetyTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("duo-safety-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        var checks = 0
        func check(_ assertion: @autoclosure () throws -> Bool, _ label: String) throws {
            guard try assertion() else { throw AppError("FAILED: " + label) }
            checks += 1
        }

        // MARK: Session sync with an unreadable account folder
        let base = root.appendingPathComponent("Claude")
        let store = root.appendingPathComponent("Duo")
        let sessions = base.appendingPathComponent("claude-code-sessions")
        let folderA = sessions.appendingPathComponent(UUID().uuidString.lowercased()).appendingPathComponent(UUID().uuidString.lowercased())
        let folderB = sessions.appendingPathComponent(UUID().uuidString.lowercased()).appendingPathComponent(UUID().uuidString.lowercased())
        for f in [folderA, folderB] { try fm.createDirectory(at: f, withIntermediateDirectories: true) }
        let id = "local_" + UUID().uuidString.lowercased()
        try Data(#"{"title":"healthy"}"#.utf8).write(to: folderA.appendingPathComponent(id + ".json"))

        _ = try SessionSync.sync(base: base, store: store)
        try check(fm.fileExists(atPath: folderB.appendingPathComponent(id + ".json").path), "first sync copies the session to the other account")

        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folderB.path)
        let unreadable = (try? fm.contentsOfDirectory(atPath: folderB.path)) == nil
        if unreadable {
            var threw = false
            do { _ = try SessionSync.sync(base: base, store: store) } catch { threw = true }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folderB.path)
            try check(threw, "sync stops when an account folder can't be read")
            try check(fm.fileExists(atPath: folderA.appendingPathComponent(id + ".json").path), "healthy copy in the other account stays in place")
            try check(fm.fileExists(atPath: folderB.appendingPathComponent(id + ".json").path), "unreadable folder's copy is untouched")
            let trash = store.appendingPathComponent("session-trash")
            let trashed = (try? fm.subpathsOfDirectory(atPath: trash.path))?.filter { $0.hasSuffix(".json") } ?? []
            try check(trashed.isEmpty, "nothing was moved to Duo's session trash")
            _ = try SessionSync.sync(base: base, store: store)
            try check(fm.fileExists(atPath: folderA.appendingPathComponent(id + ".json").path) &&
                      fm.fileExists(atPath: folderB.appendingPathComponent(id + ".json").path), "next readable sync keeps both copies")
        } else {
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folderB.path)
            print("NOTE: running with privileges that ignore folder permissions; unreadable-folder checks skipped.")
        }

        var listingThrew = false
        do { _ = try SessionSync.sessionIds(in: root.appendingPathComponent("missing")) } catch { listingThrew = true }
        try check(listingThrew, "a failed folder listing is reported, never treated as empty")

        // MARK: Backup identity and format
        let current = try JSONEncoder.app.encode(DuoBackup(settings: Settings(), prompts: [], accounts: []))
        try check(DuoBackup.check(current) == .ok, "a backup from this version is accepted")
        let legacy = Data(#"{"format":1,"app":"Claude Duo","version":"0.5.0","createdAt":"2026-11-29T00:00:00Z","settings":{},"prompts":[],"accounts":[]}"#.utf8)
        try check(DuoBackup.check(legacy) == .ok, "an existing 0.5.0 backup stays compatible")
        try check((try? JSONDecoder.app.decode(DuoBackup.self, from: legacy)) != nil, "an existing 0.5.0 backup still decodes")
        let future = Data(#"{"format":2,"app":"Claude Duo","settings":{},"prompts":[],"accounts":[]}"#.utf8)
        try check(DuoBackup.check(future) == .unsupported(2), "an unsupported format is rejected")
        let other = Data(#"{"format":1,"app":"Other App","settings":{},"prompts":[],"accounts":[]}"#.utf8)
        try check(DuoBackup.check(other) == .notDuo, "another app's file is rejected")
        try check(DuoBackup.check(Data(#"{"settings":{},"prompts":[],"accounts":[]}"#.utf8)) == .notDuo, "a file with no app or format is rejected")
        try check(DuoBackup.check(Data("not json".utf8)) == .notDuo, "non-JSON is rejected")

        // MARK: Owner-only export
        let out = root.appendingPathComponent("Claude Duo Backup.json")
        try DuoBackup.writePrivate(current, to: out)
        func mode(_ url: URL) throws -> Int { (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? -1) & 0o777 }
        try check(try mode(out) == 0o600, "backup is written owner-only (0600)")
        try check(try Data(contentsOf: out) == current, "backup content is written intact")
        try Data("old".utf8).write(to: out)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: out.path)
        try DuoBackup.writePrivate(current, to: out)
        try check(try mode(out) == 0o600 && Data(contentsOf: out) == current, "replacing an existing file is also owner-only")
        let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }
        try check(leftovers.isEmpty, "no temporary files are left behind")

        print("PASS \(checks) safety fixture checks (session sync, backup checks, private export).")
    }
}
