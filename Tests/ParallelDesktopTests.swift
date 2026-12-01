import Foundation
import AppKit
import SQLite3

@main
struct ParallelDesktopTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("switcher-fixtures-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var checks = 0
        func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw AppError("FAIL: " + message) }; checks += 1
        }
        func object(_ file: URL) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        }
        let old = Data(#"{"profiles":[{"id":"00000000-0000-0000-0000-000000000001","name":"Existing Account"}],"activeId":"00000000-0000-0000-0000-000000000001","settings":{"mode":"ask","chromeProfileDir":"Default","switchChromeExtension":true}}"#.utf8)
        let decoded = try JSONDecoder.app.decode(AppState.self, from: old)
        try check(!decoded.settings.parallelDesktops, "existing installs default to single-account mode")
        try check(decoded.profiles.count == 1 && decoded.profiles[0].desktop == nil, "existing login record remains readable")
        try check(decoded.settings.switchChromeExtension, "existing Chrome preference remains intact")
        try check(decoded.settings.useGlass, "old settings receive the new glass appearance default")
        let a = decoded.profiles[0].id, b = UUID()
        let personal = DesktopOptions.suggested(name: "Personal", index: 0)
        let work = DesktopOptions.suggested(name: "Work", index: 1)
        try check(personal.appearance == .light && work.appearance == .dark, "Personal light, Work dark defaults")
        try check(personal.color != work.color, "distinct account colors")
        let snapshot = root.appendingPathComponent("saved-login")
        try fm.createDirectory(at: snapshot.appendingPathComponent("Local Storage"), withIntermediateDirectories: true)
        try Data("cookie-A".utf8).write(to: snapshot.appendingPathComponent("Cookies"))
        try Data("local-A".utf8).write(to: snapshot.appendingPathComponent("Local Storage/state"))
        try Data(#"{"oauth:token":"fake-token-A","lastKnownAccountUuid":"account-A","unrelated":"do-not-copy"}"#.utf8)
            .write(to: snapshot.appendingPathComponent("auth-config.json"))
        let original = try Data(contentsOf: snapshot.appendingPathComponent("Cookies"))
        let desktops = root.appendingPathComponent("desktops")
        try DesktopStore.prepare(a, snapshot: snapshot, options: personal, root: desktops)
        try DesktopStore.prepare(b, snapshot: nil, options: work, root: desktops)
        let pa = DesktopStore.dataDirectory(a, root: desktops), pb = DesktopStore.dataDirectory(b, root: desktops)
        try check(pa != pb, "unique directories for accounts")
        let ca = try object(pa.appendingPathComponent("config.json")), cb = try object(pb.appendingPathComponent("config.json"))
        try check(ca["userThemeMode"] as? String == "light" && cb["userThemeMode"] as? String == "dark", "independent theme files")
        try check(ca["lastKnownAccountUuid"] as? String == "account-A", "saved account identity imported")
        try check(cb["oauth:token"] == nil && !fm.fileExists(atPath: pb.appendingPathComponent("Cookies").path), "new account receives no other account credentials")
        try check(ca["unrelated"] == nil, "only authentication config copied")
        let preservedCookie = try Data(contentsOf: snapshot.appendingPathComponent("Cookies"))
        try check(preservedCookie == original, "original saved login unchanged")
        try Data("independent-B".utf8).write(to: pb.appendingPathComponent("Cookies"))
        let unchangedA = try Data(contentsOf: pa.appendingPathComponent("Cookies"))
        try check(unchangedA == original, "account B cannot overwrite A by writing its own file")
        try DesktopStore.prepare(a, snapshot: nil, options: work, root: desktops)
        let notOverwritten = try object(pa.appendingPathComponent("config.json"))
        try check(notOverwritten["userThemeMode"] as? String == "light", "reenabling preserves an existing desktop")
        try DesktopStore.applyAppearance(.dark, data: pa)
        let changed = try object(pa.appendingPathComponent("config.json"))
        try check(changed["oauth:token"] as? String == "fake-token-A", "theme change retains auth")
        let stillB = try object(pb.appendingPathComponent("config.json"))
        try check(stillB["userThemeMode"] as? String == "dark", "theme change leaves other account alone")
        let export = root.appendingPathComponent("exported-login")
        try Snapshot.capture(to: export, base: pa)
        let exported = try object(export.appendingPathComponent("auth-config.json"))
        try check(exported["lastKnownAccountUuid"] as? String == "account-A", "mode-off export retains latest identity")
        try check(exported["userThemeMode"] == nil, "mode-off export only captures auth")
        let corrupt = root.appendingPathComponent("corrupt")
        try fm.createDirectory(at: corrupt, withIntermediateDirectories: true)
        let broken = Data("broken config".utf8)
        try broken.write(to: corrupt.appendingPathComponent("config.json"))
        do { try DesktopStore.applyAppearance(.light, data: corrupt); throw AppError("accepted broken config") }
        catch { let kept = try Data(contentsOf: corrupt.appendingPathComponent("config.json")); try check(kept == broken, "bad config is kept intact") }
        let badSnapshot = root.appendingPathComponent("bad-snapshot")
        try fm.createDirectory(at: badSnapshot, withIntermediateDirectories: true)
        try broken.write(to: badSnapshot.appendingPathComponent("auth-config.json"))
        let failed = UUID()
        do { try DesktopStore.prepare(failed, snapshot: badSnapshot, options: work, root: desktops); throw AppError("accepted broken snapshot") }
        catch { try check(!fm.fileExists(atPath: DesktopStore.dataDirectory(failed, root: desktops).path), "failed preparation publishes no partial profile") }
        var enabled = decoded
        enabled.profiles[0].desktop = personal; enabled.settings.parallelDesktops = true
        enabled.settings.useGlass = false
        let roundtrip = try JSONDecoder.app.decode(AppState.self, from: JSONEncoder.app.encode(enabled))
        try check(roundtrip.settings.parallelDesktops && roundtrip.profiles[0].desktop == personal, "new settings persist")
        try check(!roundtrip.settings.useGlass, "glass appearance can be disabled and stays disabled")
        enabled.settings.parallelDesktops = false
        let off = try JSONDecoder.app.decode(AppState.self, from: JSONEncoder.app.encode(enabled))
        try check(!off.settings.parallelDesktops && off.profiles[0].desktop == personal, "disabling retains appearance preferences")
        try check(fm.fileExists(atPath: pa.path) && fm.fileExists(atPath: pb.path), "disabling retains separate data")
        try check(DesktopStore.dedicatedChromeProfile(a) != DesktopStore.dedicatedChromeProfile(b), "distinct Chrome profiles")
        for input in ["../Default", "/tmp", "..", "", "one/two", "one\\two"] {
            try check(!DesktopChrome.validProfile(input), "reject invalid Chrome profile")
        }
        try check(DesktopChrome.validProfile("Profile 1"), "accept ordinary Chrome profile with spaces")
        var chromeA = Profile(id: a, name: "Personal"), chromeB = Profile(id: b, name: "Work")
        chromeA.desktop = personal; chromeB.desktop = work
        try DesktopChrome.validateAssignment(chromeA, among: [chromeA, chromeB])
        try check(true, "dedicated Chrome profiles do not conflict")
        chromeA.desktop?.chromeProfile = "Default"; chromeB.desktop?.chromeProfile = "Default"
        var sharedRefused = false
        do { try DesktopChrome.validateAssignment(chromeA, among: [chromeA, chromeB]) }
        catch { sharedRefused = true }
        try check(sharedRefused, "two accounts cannot be assigned one Chrome profile")
        let lockFile = DesktopStore.folder(a, root: desktops).appendingPathComponent("desktop.lock")
        var lease: DesktopLease? = try DesktopLease(file: lockFile)
        try check(lease != nil, "desktop lease acquired")
        try check(DesktopStore.leaseIsHeld(a, root: desktops), "mode change detects a desktop opening")
        var duplicateRefused = false
        do { let other = try DesktopLease(file: lockFile); withExtendedLifetime(other) {} }
        catch { duplicateRefused = true }
        try check(duplicateRefused, "duplicate desktop launch refused")
        lease = nil
        try check(!DesktopStore.leaseIsHeld(a, root: desktops), "quit releases desktop lease")
        var unsafeName = Profile(id: a, name: "Personal/../Work: Test")
        unsafeName.desktop = personal
        let apps = root.appendingPathComponent("Shortcuts")
        let shortcut = try DesktopStore.makeShortcut(unsafeName, executable: URL(fileURLWithPath: CommandLine.arguments[0]), root: apps, resourceDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        try check(shortcut.deletingLastPathComponent() == apps.appendingPathComponent(a.uuidString, isDirectory: true), "account name cannot escape shortcut parent")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: shortcut.appendingPathComponent("Contents/Info.plist")), options: [], format: nil) as! [String: Any]
        try check(plist["CSDesktopProfileID"] as? String == a.uuidString, "shortcut identifies exact account")
        try check(plist["CFBundleIdentifier"] as? String != claudeBundleID, "shortcut cannot replace Claude URL handler identity")
        try check(fm.fileExists(atPath: shortcut.appendingPathComponent("Contents/Resources/Account.icns").path), "distinct shortcut icon generated")
        let shortcutAgain = try DesktopStore.makeShortcut(unsafeName, executable: URL(fileURLWithPath: CommandLine.arguments[0]), root: apps, resourceDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        try check(shortcutAgain == shortcut, "shortcut refresh is idempotent")
        unsafeName.name = "Renamed Personal"
        let renamed = try DesktopStore.makeShortcut(unsafeName, executable: URL(fileURLWithPath: CommandLine.arguments[0]), root: apps, resourceDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        try check(fm.fileExists(atPath: renamed.path) && !fm.fileExists(atPath: shortcut.path), "rename retains new shortcut and removes old one")
        let dbFile = root.appendingPathComponent("wal-cookies.sqlite")
        var db: OpaquePointer?
        guard sqlite3_open(dbFile.path, &db) == SQLITE_OK else { throw AppError("fixture DB failed") }
        defer { sqlite3_close(db) }
        func sql(_ statement: String) throws {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw AppError("fixture SQL failed") }
        }
        try sql("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE meta(key TEXT,value TEXT); INSERT INTO meta VALUES('version','24'); CREATE TABLE cookies(host_key TEXT,name TEXT,value TEXT,encrypted_value BLOB);")
        try sql("INSERT INTO cookies VALUES('.claude.ai','sessionKey','fixture-wal-token',X'');")
        let cookies = try CookieReader.read(db: dbFile, names: ["sessionKey"])
        try check(cookies["sessionKey"] == "fixture-wal-token", "read-only cookie snapshot includes committed WAL rows")
        let missing = root.appendingPathComponent("missing.sqlite")
        var missingRefused = false
        do { _ = try CookieReader.read(db: missing, names: ["sessionKey"]) } catch { missingRefused = true }
        try check(missingRefused && !fm.fileExists(atPath: missing.path), "read-only cookie reader never creates a missing source DB")
        try check(decoded.settings.hideClaudeMenuBar, "native Claude menu-bar hiding defaults on")
        let native = root.appendingPathComponent("native/claude_desktop_config.json")
        try fm.createDirectory(at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalNative = Data(#"{"preferences":{"menuBarEnabled":true,"anotherPreference":"keep"},"mcpServers":{"fixture":{"command":"echo","env":{"FIXTURE":"not-a-secret"}}}}"#.utf8)
        try originalNative.write(to: native)
        let preferenceStore = root.appendingPathComponent("managed-preferences")
        try ClaudeMenuBar.setHidden(true, files: [native], store: preferenceStore)
        let hidden = try object(native)
        try check((hidden["preferences"] as? [String: Any])?["menuBarEnabled"] as? Bool == false, "hide uses Claude native preference")
        try check((hidden["preferences"] as? [String: Any])?["anotherPreference"] as? String == "keep", "unrelated native preference preserved")
        try check((hidden["mcpServers"] as? [String: Any]) != nil, "MCP server configuration preserved")
        try ClaudeMenuBar.setHidden(true, files: [native], store: preferenceStore)
        let backupCount = try fm.contentsOfDirectory(at: preferenceStore.appendingPathComponent("menu-bar-backups"), includingPropertiesForKeys: nil).count
        try check(backupCount == 1, "native preference backup created only once per file")
        try ClaudeMenuBar.setHidden(false, files: [native], store: preferenceStore)
        let shown = try object(native)
        try check((shown["preferences"] as? [String: Any])?["menuBarEnabled"] as? Bool == true, "off explicitly shows native Claude icon")
        try ClaudeMenuBar.restore(store: preferenceStore)
        let restoredNative = try object(native)
        try check((restoredNative["preferences"] as? [String: Any])?["menuBarEnabled"] as? Bool == true, "uninstall restores original native preference")
        try Data(#"{"preferences":{"keep":"yes"}}"#.utf8).write(to: native)
        try ClaudeMenuBar.setHidden(true, files: [native], store: preferenceStore)
        try ClaudeMenuBar.restore(store: preferenceStore)
        let restoredMissing = try object(native)
        try check((restoredMissing["preferences"] as? [String: Any])?["menuBarEnabled"] == nil, "uninstall removes a preference originally absent")
        try check((restoredMissing["preferences"] as? [String: Any])?["keep"] as? String == "yes", "uninstall retains unrelated preferences")
        try ClaudeMenuBar.setHidden(true, files: [native], store: preferenceStore)
        try Data(#"{"preferences":{"menuBarEnabled":true,"userChanged":true}}"#.utf8).write(to: native)
        try ClaudeMenuBar.restore(store: preferenceStore)
        let userChanged = try object(native)
        try check((userChanged["preferences"] as? [String: Any])?["userChanged"] as? Bool == true, "later native user change is respected")
        try broken.write(to: native)
        var corruptRefused = false
        do { try ClaudeMenuBar.setHidden(true, files: [native], store: preferenceStore) } catch { corruptRefused = true }
        let corruptKept = try Data(contentsOf: native)
        try check(corruptRefused && corruptKept == broken, "corrupt Claude config is not overwritten")
        try check(fm.fileExists(atPath: renamed.appendingPathComponent("Contents/Resources/LICENSE").path), "account shortcuts include MIT license")
        try check(fm.fileExists(atPath: renamed.appendingPathComponent("Contents/Resources/NOTICE").path), "account shortcuts include credits")
        var noHide = decoded
        noHide.settings.hideClaudeMenuBar = false
        let noHideRoundtrip = try JSONDecoder.app.decode(AppState.self, from: JSONEncoder.app.encode(noHide))
        try check(!noHideRoundtrip.settings.hideClaudeMenuBar, "hide-off preference persists")
        let configA = root.appendingPathComponent("concurrent-A/config.json")
        let configB = root.appendingPathComponent("concurrent-B/config.json")
        let jobs = DispatchGroup()
        let failures = NSLock()
        var errors = 0
        for file in [configA, configB] {
            jobs.enter()
            DispatchQueue.global().async {
                defer { jobs.leave() }
                do { try ClaudeMenuBar.setHidden(true, files: [file], store: preferenceStore) }
                catch { failures.lock(); errors += 1; failures.unlock() }
            }
        }
        jobs.wait()
        try check(errors == 0, "concurrent account launches serialize native-preference writes")
        let registry = try JSONDecoder().decode([String: ClaudeMenuBarRecord].self, from: Data(contentsOf: preferenceStore.appendingPathComponent("menu-bar-preferences.json")))
        try check(registry[configA.path] != nil && registry[configB.path] != nil, "both concurrent restoration records retained")
        print("PASS \(checks) parallel-desktop fixture checks. No live account, Chrome, Keychain or network access.")
    }
}
