// Separate Claude Desktop profiles. Never modifies or re-signs Claude.app.
import AppKit
import SwiftUI
import Darwin

/// Held for the lifetime of a named desktop. Prevents duplicate launches and mode changes mid-launch.
final class DesktopLease {
    private let descriptor: Int32
    init(file: URL) throws {
        descriptor = Darwin.open(file.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw AppError("Couldn’t lock this account’s desktop folder.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); throw AppError("This desktop is already opening or running. Wait a moment, then use Focus.")
        }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

struct DesktopOptions: Codable, Equatable {
    var appearance: DesktopAppearance = .light
    var color: DesktopColor = .blue
    var showBadge = true
    var openChrome = false
    var chromeProfile: String?

    static func suggested(name: String, index: Int) -> Self {
        let work = name.localizedCaseInsensitiveContains("work") || (index > 0 && !name.localizedCaseInsensitiveContains("personal"))
        return Self(appearance: work ? .dark : .light, color: work ? .purple : .blue)
    }
}

enum DesktopAppearance: String, Codable, CaseIterable {
    case light, dark, system
    var title: String { rawValue.capitalized }
}

enum DesktopColor: String, Codable, CaseIterable {
    case blue, purple, green, orange
    var nsColor: NSColor {
        switch self {
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .green: return .systemGreen
        case .orange: return .systemOrange
        }
    }
}

struct DesktopRuntime: Codable {
    var pid: Int32
    var launchedAt: Date
}

enum DesktopStore {
    static var root: URL { Paths.support.appendingPathComponent("desktops", isDirectory: true) }
    static func folder(_ id: UUID, root: URL = root) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    static func dataDirectory(_ id: UUID, root: URL = root) -> URL { folder(id, root: root).appendingPathComponent("data", isDirectory: true) }
    static func runtimeURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("runtime.json") }
    static func dedicatedChromeProfile(_ id: UUID) -> String { "ClaudeDuo-" + id.uuidString }

    /// Build in a staging directory, then rename. Originals and existing desktop data are never replaced.
    static func prepare(_ id: UUID, snapshot: URL?, options: DesktopOptions, root: URL = root) throws {
        let fm = FileManager.default, parent = folder(id, root: root), target = dataDirectory(id, root: root)
        guard !fm.fileExists(atPath: target.path) else { return }
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = parent.appendingPathComponent("prepare-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        var config: [String: Any] = [:]
        if let snapshot {
            for item in authItems {
                let src = snapshot.appendingPathComponent(item)
                if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: stage.appendingPathComponent(item)) }
            }
            let authURL = snapshot.appendingPathComponent("auth-config.json")
            if fm.fileExists(atPath: authURL.path) {
                guard let auth = try JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any] else {
                    throw AppError("The saved login is unreadable. Its original files have been kept.")
                }
                config = auth.filter { isAuthConfigKey($0.key) }
            }
        }
        config["userThemeMode"] = options.appearance.rawValue
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
            .write(to: stage.appendingPathComponent("config.json"), options: .atomic)
        try fm.moveItem(at: stage, to: target)
    }

    static func applyAppearance(_ appearance: DesktopAppearance, data: URL) throws {
        let file = data.appendingPathComponent("config.json")
        var config: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                throw AppError("Claude’s config is unreadable. It was kept unchanged.")
            }
            config = saved
        }
        config["userThemeMode"] = appearance.rawValue
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }

    static func application(_ id: UUID) -> NSRunningApplication? {
        guard let bytes = try? Data(contentsOf: runtimeURL(id)),
              let record = try? JSONDecoder.app.decode(DesktopRuntime.self, from: bytes),
              let app = NSRunningApplication(processIdentifier: record.pid), !app.isTerminated,
              app.bundleIdentifier == claudeBundleID,
              let date = app.launchDate, abs(date.timeIntervalSince(record.launchedAt)) < 1 else { return nil }
        return app
    }

    static func leaseIsHeld(_ id: UUID, root: URL = root) -> Bool {
        let file = folder(id, root: root).appendingPathComponent("desktop.lock")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let descriptor = Darwin.open(file.path, O_RDWR)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(descriptor, LOCK_UN); return false
    }
    static func anyRunning(_ profiles: [Profile]) -> Bool {
        profiles.contains { application($0.id) != nil || leaseIsHeld($0.id) }
    }

    static func shortcutURL(_ profile: Profile, root: URL = Paths.home.appendingPathComponent("Applications/Claude Duo Accounts")) -> URL {
        // UUID parent makes duplicate names safe. Names never supply directory components.
        let name = String(profile.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map { "/:".unicodeScalars.contains($0) ? "-" : String($0) }.joined().prefix(60))
        return root.appendingPathComponent(profile.id.uuidString, isDirectory: true)
            .appendingPathComponent("Claude \(name.isEmpty ? "Account" : name).app", isDirectory: true)
    }

    @MainActor static func icon(name: String, options: DesktopOptions) -> NSImage {
        let image = NSImage(size: NSSize(width: 512, height: 512))
        image.lockFocus()
        options.color.nsColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 24, y: 24, width: 464, height: 464), xRadius: 110, yRadius: 110).fill()
        let initials = String(name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
        let text = NSAttributedString(string: initials.isEmpty ? "C" : initials, attributes: [
            .font: NSFont.systemFont(ofSize: 205, weight: .semibold), .foregroundColor: NSColor.white])
        let size = text.size()
        text.draw(at: NSPoint(x: (512 - size.width) / 2, y: (512 - size.height) / 2 + 12))
        let label = NSAttributedString(string: options.appearance == .dark ? "DARK" : options.appearance == .light ? "LIGHT" : "AUTO",
            attributes: [.font: NSFont.systemFont(ofSize: 35, weight: .bold), .foregroundColor: NSColor.white.withAlphaComponent(0.85)])
        label.draw(at: NSPoint(x: (512 - label.size().width) / 2, y: 70))
        image.unlockFocus()
        return image
    }

    @MainActor static func makeShortcut(_ profile: Profile, executable: URL? = Bundle.main.executableURL,
                                        root: URL = Paths.home.appendingPathComponent("Applications/Claude Duo Accounts"),
                                        resourceDirectory: URL? = Bundle.main.resourceURL) throws -> URL {
        guard let executable else { throw AppError("Couldn’t locate Claude Duo. Install it in Applications first.") }
        let fm = FileManager.default, target = shortcutURL(profile, root: root), parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent("Build-" + UUID().uuidString + ".app")
        defer { try? fm.removeItem(at: stage) }
        let contents = stage.appendingPathComponent("Contents"), macOS = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try fm.copyItem(at: executable, to: macOS.appendingPathComponent("ClaudeAccount"))
        for file in ["LICENSE", "NOTICE"] {
            guard let source = resourceDirectory?.appendingPathComponent(file), fm.fileExists(atPath: source.path) else {
                throw AppError("Reinstall Claude Duo to restore its license and credits.")
            }
            try fm.copyItem(at: source, to: resources.appendingPathComponent(file))
        }
        let plist: [String: Any] = [
            "CFBundleIdentifier": "dev.marb.claudeduo.account." + profile.id.uuidString.lowercased(),
            "CFBundleName": "Claude Duo · " + profile.name, "CFBundleDisplayName": "Claude Duo · " + profile.name,
            "CFBundleExecutable": "ClaudeAccount", "CFBundlePackageType": "APPL", "CFBundleIconFile": "Account.icns",
            "CFBundleShortVersionString": Brand.version, "CFBundleVersion": Brand.build, "LSMinimumSystemVersion": "13.0",
            "NSHighResolutionCapable": true, "LSMultipleInstancesProhibited": true,
            "CSDesktopProfileID": profile.id.uuidString
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let options = profile.desktop ?? DesktopOptions()
        if let tiff = icon(name: profile.name, options: options).tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            // icns container, 512px PNG (ic09). No external icon generator is required.
            var chunk = Data("ic09".utf8); chunk.append(bigEndian(UInt32(png.count + 8))); chunk.append(png)
            var icns = Data("icns".utf8); icns.append(bigEndian(UInt32(chunk.count + 8))); icns.append(chunk)
            try icns.write(to: resources.appendingPathComponent("Account.icns"))
        }
        let sign = Process(); sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", stage.path]
        sign.standardOutput = FileHandle.nullDevice; sign.standardError = FileHandle.nullDevice
        try sign.run(); sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw AppError("Couldn’t sign the account shortcut.") }
        // Only generated shortcuts under this UUID are replaced; data is elsewhere.
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: stage, to: target)
        for old in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            where old.standardizedFileURL.path != target.standardizedFileURL.path && old.pathExtension == "app" {
            // A prior rename may have left an older generated shortcut.
            let info = NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist"))
            if info?["CSDesktopProfileID"] as? String == profile.id.uuidString { try? fm.removeItem(at: old) }
        }
        return target
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        var v = value.bigEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }
}

enum DesktopChrome {
    static let storeURL = "https://chromewebstore.google.com/detail/claude/" + ChromeExtension.id
    static func profiles() -> [(dir: String, name: String)] {
        guard let data = try? Data(contentsOf: ChromeExtension.dataDir.appendingPathComponent("Local State")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: [String: Any]] else { return [] }
        return cache.keys.sorted().map { ($0, cache[$0]?["name"] as? String ?? $0) }
    }
    static func validProfile(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
    static func validateAssignment(_ profile: Profile, among profiles: [Profile]) throws {
        let directory = profile.desktop?.chromeProfile ?? DesktopStore.dedicatedChromeProfile(profile.id)
        guard validProfile(directory) else { throw AppError("Invalid Chrome profile folder.") }
        guard !profiles.contains(where: {
            $0.id != profile.id && ($0.desktop?.chromeProfile ?? DesktopStore.dedicatedChromeProfile($0.id)) == directory
        }) else {
            throw AppError("This Chrome profile is assigned to another Claude account. Choose a different profile in Account Appearance & Browser.")
        }
    }
    @MainActor static func open(_ profile: Profile, setup: Bool = false) throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ChromeExtension.bundleID) else {
            throw AppError("Install Google Chrome first.")
        }
        let directory = profile.desktop?.chromeProfile ?? DesktopStore.dedicatedChromeProfile(profile.id)
        guard validProfile(directory) else { throw AppError("Invalid Chrome profile folder.") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--profile-directory=" + directory, "--new-window", setup ? storeURL : "https://claude.ai"]
        // Chrome forwards to its existing process. No cookie swap or Chrome restart.
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error { Task { @MainActor in alert("Couldn’t open Chrome", error.localizedDescription) } }
        }
    }
}

@MainActor
extension AppModel {
    func updateDesktopStatus() {
        let ids = Set(state.profiles.filter { DesktopStore.application($0.id) != nil }.map(\.id))
        if runningDesktops != ids { runningDesktops = ids }
    }

    func promptDesktopMode() {
        guard busy == nil else { return }
        if state.settings.parallelDesktops {
            guard !DesktopStore.anyRunning(state.profiles) else {
                alert("Close separate desktops first", "Quit each separate Claude window using its named Dock shortcut → Quit. Then turn this setting off. Each account’s data and appearance will be kept.")
                return
            }
            guard confirm("Use one account at a time?", "Saves the separate desktop logins to the switcher and returns to the original Claude app. If the original app is open, it will close once. Separate desktop data and appearance are kept for next time.", ok: "Turn Off") else { return }
            Task {
                await perform("Returning to one account at a time…") {
                    guard !DesktopStore.anyRunning(self.state.profiles) else { throw AppError("Close separate desktops first.") }
                    try await ClaudeDesktop.quit()
                    let backup = try Snapshot.backup()
                    do {
                        for profile in self.state.profiles {
                            let data = DesktopStore.dataDirectory(profile.id)
                            guard FileManager.default.fileExists(atPath: data.path) else { continue }
                            try Snapshot.capture(to: self.profileDir(profile.id), base: data)
                        }
                        if let id = self.state.activeId { try Snapshot.restore(from: self.profileDir(id)) }
                        self.state.settings.parallelDesktops = false
                    } catch {
                        try? Snapshot.restore(from: backup)
                        ClaudeDesktop.launch(); throw error
                    }
                    ClaudeDesktop.launch()
                }
            }
            return
        }
        guard !state.profiles.isEmpty else {
            alert("Import your current account first", "Use Import Current Login, then enable separate desktops.")
            return
        }
        guard confirm("Enable separate desktops?", "Claude will close once so its current login can be copied safely. Finish running tasks first. Each account gets its own login and appearance. Your original data and saved logins are kept. Local Code and Cowork history stays in the original app; new separate desktops start their own local history.", ok: "Enable") else { return }
        Task {
            await perform("Preparing separate desktops…") {
                // This is the only migration of a live login, and it happens after the explicit setup dialog.
                guard !DesktopStore.anyRunning(self.state.profiles) else { throw AppError("Close separate desktops before setup.") }
                try await ClaudeDesktop.quit()
                do {
                    _ = try Snapshot.backup()
                    if let active = self.state.activeId { try Snapshot.capture(to: self.profileDir(active)) }
                    for (index, profile) in self.state.profiles.enumerated() {
                        let options = profile.desktop ?? .suggested(name: profile.name, index: index)
                        try DesktopStore.prepare(profile.id, snapshot: self.profileDir(profile.id), options: options)
                    }
                    for index in self.state.profiles.indices where self.state.profiles[index].desktop == nil {
                        self.state.profiles[index].desktop = .suggested(name: self.state.profiles[index].name, index: index)
                    }
                    self.state.settings.parallelDesktops = true
                } catch {
                    ClaudeDesktop.launch()
                    throw error
                }
            }
        }
    }

    func openDesktop(_ id: UUID) {
        guard busy == nil, state.settings.parallelDesktops, let profile = state.profiles.first(where: { $0.id == id }) else { return }
        if let app = DesktopStore.application(id) { app.activate(options: [.activateAllWindows]); return }
        guard !DesktopStore.leaseIsHeld(id) else { return }
        do {
            let options = profile.desktop ?? DesktopOptions()
            if options.openChrome { try DesktopChrome.validateAssignment(profile, among: state.profiles) }
            try DesktopStore.prepare(id, snapshot: nil, options: options)
            let shortcut = try DesktopStore.makeShortcut(profile)
            NSWorkspace.shared.openApplication(at: shortcut, configuration: .init()) { _, error in
                if let error { Task { @MainActor in alert("Couldn’t open desktop", error.localizedDescription) } }
            }
        } catch { alert("Couldn’t open desktop", error.localizedDescription) }
    }

    func openAllDesktops() { for profile in state.profiles { openDesktop(profile.id) } }

    func addDesktopAccount(name: String) async {
        guard busy == nil else { return }
        var profile = Profile(name: name)
        profile.desktop = .suggested(name: name, index: state.profiles.count)
        do {
            try DesktopStore.prepare(profile.id, snapshot: nil, options: profile.desktop!)
            state.profiles.append(profile)
            openDesktop(profile.id)
        } catch { alert("Couldn’t create desktop", error.localizedDescription) }
    }

    func openAccountChrome(_ id: UUID, setup: Bool) {
        guard let profile = state.profiles.first(where: { $0.id == id }) else { return }
        do {
            try DesktopChrome.validateAssignment(profile, among: state.profiles)
            try DesktopChrome.open(profile, setup: setup)
        }
        catch { alert("Couldn’t open Chrome", error.localizedDescription) }
    }
}

// A small, named Dock app per account. Claude itself remains the original signed app.
@MainActor
final class DesktopShortcutDelegate: NSObject, NSApplicationDelegate {
    let profile: Profile
    private var claude: NSRunningApplication?
    private var timer: Timer?
    private var badge: NSPanel?
    private var observer: NSObjectProtocol?
    private var launching = false

    init(profile: Profile) { self.profile = profile }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let options = profile.desktop ?? DesktopOptions()
        NSApp.applicationIconImage = DesktopStore.icon(name: profile.name, options: options)
        NSApp.dockTile.badgeLabel = profile.name
        if let existing = DesktopStore.application(profile.id) {
            claude = existing
            startTracking(options)
            existing.activate(options: [.activateAllWindows]); return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
            fail("Claude Desktop is not installed."); return
        }
        do {
            try DesktopStore.applyAppearance(options.appearance, data: DesktopStore.dataDirectory(profile.id))
        } catch { fail(error.localizedDescription); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--user-data-dir=" + DesktopStore.dataDirectory(profile.id).path]
        launching = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
            Task { @MainActor in
                guard let self else { return }; self.launching = false
                guard let app, error == nil else { self.fail(error?.localizedDescription ?? "Claude did not open."); return }
                self.claude = app
                let runtime = DesktopRuntime(pid: app.processIdentifier, launchedAt: app.launchDate ?? Date())
                do { try JSONEncoder.app.encode(runtime).write(to: DesktopStore.runtimeURL(self.profile.id), options: .atomic) }
                catch { app.terminate(); self.fail("Couldn’t record the new desktop: " + error.localizedDescription); return }
                if options.openChrome {
                    do { try DesktopChrome.open(self.profile) }
                    catch { alert("Desktop opened; Chrome needs setup", error.localizedDescription) }
                }
                self.startTracking(options)
                app.activate(options: [.activateAllWindows])
            }
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        claude?.activate(options: [.activateAllWindows]); return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !launching else { return .terminateCancel }
        if let claude, !claude.isTerminated {
            // Ask only this Claude process to quit. Never terminate the other account.
            guard claude.terminate() else { return .terminateCancel }
            Task { @MainActor in
                for _ in 0..<60 {
                    if claude.isTerminated { NSApp.reply(toApplicationShouldTerminate: true); return }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                NSApp.reply(toApplicationShouldTerminate: false)
            }
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate(); badge?.orderOut(nil)
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        // A duplicate helper must not erase the first helper's runtime record.
        if let claude, claude.isTerminated { try? FileManager.default.removeItem(at: DesktopStore.runtimeURL(profile.id)) }
    }
    private func tick() {
        guard let claude, !claude.isTerminated else { NSApp.terminate(nil); return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == claude.processIdentifier {
            badge?.orderFrontRegardless()
        } else { badge?.orderOut(nil) }
    }
    private func startTracking(_ options: DesktopOptions) {
        if options.showBadge { makeBadge(options) }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    private func makeBadge(_ options: DesktopOptions) {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 800)
        let panel = NSPanel(contentRect: NSRect(x: screen.maxX - 260, y: screen.maxY - 56, width: 244, height: 38),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .floating; panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView:
            HStack(spacing: 8) {
                Circle().fill(Color(nsColor: options.color.nsColor)).frame(width: 9, height: 9)
                Text(profile.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Text(options.appearance.title).font(.system(size: 10)).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(width: 244, height: 38)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .environment(\.colorScheme, options.appearance == .dark ? .dark : .light))
        badge = panel
    }
    private func fail(_ message: String) { alert("Couldn’t launch “\(profile.name)”", message); NSApp.terminate(nil) }
}

enum DesktopShortcut {
    @MainActor static func run(_ id: UUID) {
        _ = NSApplication.shared
        do {
            let lease = try DesktopLease(file: DesktopStore.folder(id).appendingPathComponent("desktop.lock"))
            let state = try JSONDecoder.app.decode(AppState.self, from: Data(contentsOf: Paths.state))
            guard state.settings.parallelDesktops else { throw AppError("Separate desktops are disabled. Enable them in Claude Duo Settings first.") }
            guard let profile = state.profiles.first(where: { $0.id == id }) else { throw AppError("This account is no longer listed in Claude Duo.") }
            if profile.desktop?.openChrome == true { try DesktopChrome.validateAssignment(profile, among: state.profiles) }
            try ClaudeMenuBar.setHidden(state.settings.hideClaudeMenuBar,
                files: [ClaudeMenuBar.preferenceFile(data: DesktopStore.dataDirectory(id))], store: Paths.support)
            let delegate = DesktopShortcutDelegate(profile: profile)
            NSApp.setActivationPolicy(.regular); NSApp.delegate = delegate
            withExtendedLifetime((delegate, lease)) { NSApp.run() }
        } catch { alert("Account shortcut unavailable", error.localizedDescription) }
    }
}

@MainActor
final class DesktopSettingsWindow {
    static var window: NSWindow?
    static func show(model: AppModel, id: UUID) {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 450),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Account Appearance & Browser"
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: DesktopSettingsView(model: model, id: id))
        panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        window?.close(); window = panel
    }
}

struct DesktopSettingsView: View {
    @ObservedObject var model: AppModel
    let id: UUID
    private var profile: Profile? { model.state.profiles.first { $0.id == id } }
    private var options: DesktopOptions { profile?.desktop ?? DesktopOptions() }
    private func binding<T>(_ keyPath: WritableKeyPath<DesktopOptions, T>) -> Binding<T> {
        Binding(get: { options[keyPath: keyPath] }, set: { value in
            guard let i = model.state.profiles.firstIndex(where: { $0.id == id }) else { return }
            var updated = options; updated[keyPath: keyPath] = value; model.state.profiles[i].desktop = updated
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(profile?.name ?? "Account", systemImage: "person.crop.circle.fill").font(.title2.bold())
            Picker("Appearance", selection: binding(\.appearance)) {
                ForEach(DesktopAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Account color", selection: binding(\.color)) {
                ForEach(DesktopColor.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            Toggle("Show account badge while Claude is active", isOn: binding(\.showBadge))
            Divider()
            Toggle("Open this account’s Chrome profile with Claude", isOn: binding(\.openChrome))
            Picker("Chrome profile", selection: Binding(get: { options.chromeProfile ?? "" }, set: { value in
                guard let i = model.state.profiles.firstIndex(where: { $0.id == id }) else { return }
                var updated = options; updated.chromeProfile = value.isEmpty ? nil : value; model.state.profiles[i].desktop = updated
            })) {
                Text("Separate profile for this account").tag("")
                ForEach(DesktopChrome.profiles(), id: \.dir) { Text($0.name + " · " + $0.dir).tag($0.dir) }
            }
            HStack {
                Button("Open Chrome") { model.openAccountChrome(id, setup: false) }
                Button("Set Up Extension…") { model.openAccountChrome(id, setup: true) }
            }
            Text("In this Chrome profile, install the Claude extension and sign in to the same Claude account. Repeat in a different profile for your other account.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("Changes apply the next time this separate desktop opens. Light and dark use Claude’s saved appearance preference. If Claude changes it after sign-in, select the same theme in Claude Settings → Appearance.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }.padding(22).frame(width: 430, height: 450)
    }
}
