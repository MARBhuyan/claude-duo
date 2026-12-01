import AppKit
import SwiftUI

@MainActor
final class SettingsSyncWindow: NSObject, NSWindowDelegate {
    private static var current: SettingsSyncWindow?
    let controller: SettingsSyncController
    private let window: NSWindow
    static func show(model: AppModel, memoryOnly: Bool = false) {
        model.reconcileActiveAccount()
        if let current {
            if current.controller.memoryOnly == memoryOnly || current.controller.running {
                if current.controller.memoryOnly && !current.controller.running { current.controller.refreshActiveTarget() }
                current.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
            }
            current.window.delegate = nil
            current.window.close()
            Self.current = nil
        }
        let owner = SettingsSyncWindow(model: model, memoryOnly: memoryOnly)
        current = owner
        NSApp.activate(ignoringOtherApps: true)
        owner.window.center()
        owner.window.makeKeyAndOrderFront(nil)
    }
    private init(model: AppModel, memoryOnly: Bool) {
        controller = SettingsSyncController(model: model, memoryOnly: memoryOnly)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 650),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = memoryOnly ? "Sync Memory" : "Sync Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: SettingsSyncView(controller: controller))
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !controller.running }
    func windowWillClose(_ notification: Notification) { Self.current = nil }
}

@MainActor
final class SettingsSyncController: ObservableObject {
    let model: AppModel
    let memoryOnly: Bool
    @Published var sourceID: UUID { didSet { invalidatePreview() } }
    @Published var targetID: UUID { didSet { invalidatePreview() } }
    @Published var skills = true { didSet { invalidatePreview() } }
    @Published var plugins = true { didSet { invalidatePreview() } }
    @Published var preferences = true { didSet { invalidatePreview() } }
    @Published var memory = false { didSet { invalidatePreview() } }
    @Published var running = false
    @Published var status = "Ready. Nothing syncs until you click Sync Now or Preview."
    @Published var detail = ""
    @Published var reportFolder: URL?
    @Published var pendingMemoryImport: MemoryPendingImport?
    private var task: Task<Void, Never>?
    private var memoryPreviewFingerprint: String?
    init(model: AppModel, memoryOnly: Bool = false) {
        self.model = model
        self.memoryOnly = memoryOnly
        let profiles = model.state.profiles
        if memoryOnly {
            let active = model.state.activeId ?? profiles.first?.id ?? UUID()
            targetID = active
            sourceID = profiles.first { $0.id != active }?.id ?? UUID()
            skills = false; plugins = false; preferences = false; memory = true
            status = model.state.settings.parallelDesktops ? "Preview first. Choose a source and destination account." : "Preview first. The active account is the destination."
        } else {
            let storedSource = UserDefaults.standard.string(forKey: "settingsSync.source").flatMap(UUID.init(uuidString:))
            let storedTarget = UserDefaults.standard.string(forKey: "settingsSync.target").flatMap(UUID.init(uuidString:))
            let source = profiles.first { $0.id == storedSource }
                ?? profiles.first { $0.id == model.state.activeId } ?? profiles.first
            let chosenSource = source?.id ?? UUID()
            sourceID = chosenSource
            targetID = profiles.first { $0.id == storedTarget && $0.id != chosenSource }?.id
                ?? profiles.first { $0.id != chosenSource }?.id ?? UUID()
        }
    }
    var pendingMemoryExists: Bool { memory && MemorySyncHistory.hasPending(root: Paths.support, source: sourceID, target: targetID) }
    var valid: Bool { sourceID != targetID && (skills || plugins || preferences || memory) && model.state.profiles.count > 1 }
    var canSync: Bool { valid && (!memoryOnly || memoryPreviewFingerprint != nil) && !pendingMemoryExists }
    func refreshActiveTarget() {
        guard memoryOnly, !model.state.settings.parallelDesktops else { return }
        model.reconcileActiveAccount()
        guard let active = model.state.activeId, targetID != active else { return }
        targetID = active
        if sourceID == active { sourceID = model.state.profiles.first { $0.id != active }?.id ?? UUID() }
    }
    private func invalidatePreview() {
        guard !running else { return }
        status = memoryOnly ? (model.state.settings.parallelDesktops ? "Preview first. Choose a source and destination account." : "Preview first. The active account is the destination.") : "Ready. Nothing syncs until you click Sync Now or Preview."
        detail = ""; reportFolder = nil
        memoryPreviewFingerprint = nil
        reloadMemoryRequest()
    }
    func reloadMemoryRequest() {
        guard memory else { pendingMemoryImport = nil; return }
        do {
            pendingMemoryImport = try MemorySyncHistory.pending(root: Paths.support, source: sourceID, target: targetID)
            if let pendingMemoryImport { reportFolder = URL(fileURLWithPath: pendingMemoryImport.backupPath) }
        } catch { status = "The pending memory request could not be read. Keep its files and inspect the private report before retrying." }
    }
    func reviewMemoryRequest(_ reviewed: Bool) {
        let message = reviewed
            ? "Only continue after checking the destination memory. This records your review; Claude may have rewritten or omitted details."
            : "This does not undo or verify the previous request. Another import may repeat facts. Check Claude’s destination memory first."
        guard !running, confirm(reviewed ? "Mark this memory import reviewed?" : "Allow another memory attempt?", message, ok: reviewed ? "Mark Reviewed" : "Allow Retry") else { return }
        do {
            try MemorySyncHistory.resolvePending(root: Paths.support, source: sourceID, target: targetID, reviewed: reviewed)
            pendingMemoryImport = nil; memoryPreviewFingerprint = nil
            status = reviewed ? "Marked reviewed by you. Preview again before importing more." : "Previous attempt cleared. Preview again before retrying."
        } catch { status = error.localizedDescription }
    }
    func checkMemoryRequestStatus() {
        guard !running, let target = model.state.profiles.first(where: { $0.id == targetID }),
              let email = target.email, let org = target.orgId else { return }
        let db = model.loginDirectory(targetID).appendingPathComponent("Cookies")
        running = true; model.busy = "Checking memory request…"
        task = Task { [self] in
            defer { running = false; model.busy = nil; task = nil }
            do {
                let login = try UsageClient.login(cookiesDB: db)
                let api = try ClaudeSettingsClient(sessionKey: login.sessionKey, org: org, readOnly: true)
                defer { api.close() }
                _ = try await SyncInventory.load(api, expectedEmail: email, selection: .identityOnly)
                let response = try await api.json("GET", "/api/organizations/\(org)/melange/import_external/status")
                let known = ["pending", "processing", "running", "idle", "complete", "completed", "done", "ok", "failed", "error"]
                let state = response["status"].string.flatMap { known.contains($0) ? $0 : nil } ?? "unrecognized"
                status = "Claude import status: \(state). This does not verify every fact was retained; inspect the destination before marking reviewed."
            } catch { status = "Couldn’t check import status: " + error.localizedDescription }
        }
    }
    func cancel() { task?.cancel(); status = "Stopping after the current request…" }
    func start(previewOnly: Bool) {
        model.reconcileActiveAccount()
        reloadMemoryRequest()
        if !previewOnly && pendingMemoryExists {
            status = "The earlier memory request needs review. Check status or inspect the destination before another import."
            return
        }
        if memoryOnly && !model.state.settings.parallelDesktops && model.state.activeId != targetID {
            refreshActiveTarget()
            status = "The active account changed. Review the From and To accounts, then Preview again."
            return
        }
        if memory && !previewOnly && memoryPreviewFingerprint == nil {
            status = "Preview memory before importing it."
            return
        }
        guard valid, !running, model.busy == nil,
              let source = model.state.profiles.first(where: { $0.id == sourceID }),
              let target = model.state.profiles.first(where: { $0.id == targetID }),
              let sourceEmail = source.email, let targetEmail = target.email,
              let sourceOrg = source.orgId, let targetOrg = target.orgId else {
            status = "Choose two saved accounts with known email addresses and organizations."
            return
        }
        if !memoryOnly {
            UserDefaults.standard.set(sourceID.uuidString, forKey: "settingsSync.source")
            UserDefaults.standard.set(targetID.uuidString, forKey: "settingsSync.target")
        }
        let sourceDB = model.loginDirectory(sourceID).appendingPathComponent("Cookies")
        let targetDB = model.loginDirectory(targetID).appendingPathComponent("Cookies")
        let includeSkills = skills, includePlugins = plugins, includePreferences = preferences, includeMemory = memory
        let approvedMemoryFingerprint = memoryPreviewFingerprint
        let memoryBaseline = includeMemory ? MemorySyncHistory.load(root: Paths.support, source: sourceID, target: targetID) : [:]
        let historyKey = "settingsSync.plugins.\(sourceID.uuidString).\(targetID.uuidString)"
        let history = UserDefaults.standard.data(forKey: historyKey).flatMap { try? JSONDecoder().decode([SyncPlugin].self, from: $0) } ?? []
        running = true; status = "Checking both accounts…"; detail = ""; reportFolder = nil
        model.busy = "Reading settings…"
        task = Task { [self] in
            defer { running = false; model.busy = nil; task = nil }
            do {
                let clients = try await Task.detached { () throws -> (ClaudeSettingsClient, ClaudeSettingsClient) in
                    let sourceLogin = try UsageClient.login(cookiesDB: sourceDB)
                    let targetLogin = try UsageClient.login(cookiesDB: targetDB)
                    return (try ClaudeSettingsClient(sessionKey: sourceLogin.sessionKey, org: sourceOrg, readOnly: true),
                            try ClaudeSettingsClient(sessionKey: targetLogin.sessionKey, org: targetOrg, readOnly: previewOnly))
                }.value
                defer { clients.0.close(); clients.1.close() }
                let plan = try await SettingsSyncPlan.build(sourceAPI: clients.0, targetAPI: clients.1,
                                                            sourceEmail: sourceEmail, targetEmail: targetEmail,
                                                            includeSkills: includeSkills, includePlugins: includePlugins, includePreferences: includePreferences,
                                                            previouslySyncedPlugins: history)
                let memoryPlan = includeMemory ? try await MemorySyncPlan.build(sourceAPI: clients.0, targetAPI: clients.1,
                                                                               baseline: memoryBaseline) : nil
                if !previewOnly, let memoryPlan, approvedMemoryFingerprint != memoryPlan.fingerprint {
                    throw SettingsSyncError("Memory changed since Preview. Preview again before importing.")
                }
                try Task.checkCancellation()
                let preferenceNames = plan.preferences.keys.sorted().map { SyncPolicy.preferenceLabels[$0] ?? $0 }
                let lines = (plan.workFunction == nil ? [] : ["Preference: Work category"])
                    + preferenceNames.map { "Preference: \($0)" }
                    + (plan.notifications.isEmpty ? [] : ["Notifications: \(plan.notifications.count) features"])
                    + plan.skills.map { "Skill: \($0.source.name)\($0.replaceContent ? " (copy/update)" : " (enabled state)")" }
                    + plan.plugins.map { "Plugin: \($0.name) (\($0.enabled ? "turn on" : "turn off"))" }
                let memoryLines = ["From: \(sourceEmail)", "To: \(targetEmail)",
                                   memoryPlan.map { "Memory: \($0.summary)." } ?? "",
                                   "Only general account memory is included; project memory stays separate.", ""]
                                  + (memoryPlan?.candidates.map { "Import: \($0.path)" } ?? [])
                let settingsLines = ["From: \(sourceEmail)", "To: \(targetEmail)",
                                     "Source: \(plan.source.skills.filter(\.own).count) custom skills, \(plan.source.plugins.count) enabled plugins.",
                                     "Destination: \(plan.target.skills.filter(\.own).count) custom skills, \(plan.target.plugins.count) enabled plugins.", ""]
                                    + lines + [""] + plan.notes
                detail = (memoryOnly ? memoryLines : settingsLines).joined(separator: "\n")
                if previewOnly {
                    memoryPreviewFingerprint = memoryPlan?.fingerprint
                    status = memoryOnly ? "Preview: \(memoryPlan?.summary ?? "no memory changes"). No changes made."
                        : "Preview only: \(plan.summary). No changes made."
                    return
                }
                guard plan.changes > 0 || memoryPlan != nil else {
                    if includePlugins { UserDefaults.standard.set(try JSONEncoder().encode(plan.source.plugins), forKey: historyKey) }
                    status = plan.skippedCount == 0 ? "No supported differences found. Nothing was changed." : "No automatic changes. \(plan.skippedCount) items were not copied; review the notes."
                    return
                }
                var settingsSummary = "No skills, plugins or preferences needed changes."
                var completed: [String] = []
                var notes = plan.notes
                if plan.changes > 0 {
                    model.busy = "Syncing settings…"
                    let report = try await SettingsSyncRunner.apply(plan, api: clients.1,
                        backupRoot: Paths.support.appendingPathComponent("settings-sync-backups")) { [weak self] message in
                            await MainActor.run { self?.status = message }
                        }
                    reportFolder = URL(fileURLWithPath: report.backupPath)
                    settingsSummary = report.summary
                    completed = report.completed
                    notes = report.notes
                }
                if includePlugins { UserDefaults.standard.set(try JSONEncoder().encode(plan.source.plugins), forKey: historyKey) }
                var memoryMessage = ""
                if let memoryPlan {
                    model.busy = "Importing memory…"
                    let result = try await MemorySyncResult.apply(memoryPlan, sourceAPI: clients.0, targetAPI: clients.1,
                                                                  backupRoot: Paths.support.appendingPathComponent("settings-sync-backups"),
                                                                  pendingURL: MemorySyncHistory.pendingURL(root: Paths.support, source: sourceID, target: targetID))
                    try MemorySyncHistory.save(result.baseline, root: Paths.support, source: sourceID, target: targetID)
                    if let folder = result.folder { reportFolder = folder }
                    memoryMessage = result.message
                    memoryPreviewFingerprint = nil
                    reloadMemoryRequest()
                }
                status = memoryOnly ? memoryMessage : (memoryMessage.isEmpty ? settingsSummary : "\(settingsSummary) Memory import submitted or checked.")
                detail = memoryOnly ? memoryMessage : (completed.map { "Verified: \($0)" } + ["", memoryMessage, ""] + notes).joined(separator: "\n")
                switchLog("settings-sync: \(completed.count) verified settings changes; memory import \(memoryMessage.isEmpty ? "off" : "handled")")
            } catch is CancellationError {
                reloadMemoryRequest()
                status = "Sync stopped. Any completed changes remain; review the backup report before retrying."
            } catch {
                reloadMemoryRequest()
                reportFolder = (error as? SyncRunFailure)?.folder ?? SyncDiagnostics.save(error, operation: memoryOnly ? "Memory import" : "Settings sync", root: Paths.support)
                status = "Sync needs attention — open the private report"
                detail = error.localizedDescription
                // Safe fixed message: never log HTTP response bodies or session material.
                switchLog("settings-sync: stopped; see configuration window for details")
            }
        }
    }
}

struct SettingsSyncView: View {
    @ObservedObject var controller: SettingsSyncController
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(controller.memoryOnly ? "Sync Memory" : "Sync Settings").font(.title2.weight(.semibold))
                Text(controller.memoryOnly ? (controller.model.state.settings.parallelDesktops ? "Copy new or changed memory between the selected accounts." : "Copy new or changed memory from the other account to the active account.") : "Copy skills, catalog plugin states and supported cloud preferences from one account to another.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(spacing: 10) {
                accountPicker("From", selection: $controller.sourceID)
                if controller.memoryOnly && !controller.model.state.settings.parallelDesktops {
                    HStack {
                        Text("To").frame(width: 38, alignment: .leading)
                        Text(controller.model.state.profiles.first(where: { $0.id == controller.targetID })?.email ?? "Active account")
                            .font(.callout.weight(.medium))
                        Text("(active)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    accountPicker("To", selection: $controller.targetID)
                }
            }.disabled(controller.running)
            if !controller.memoryOnly {
                HStack(spacing: 22) {
                    Toggle("Skills", isOn: $controller.skills)
                    Toggle("Plugins", isOn: $controller.plugins)
                    Toggle("Preferences", isOn: $controller.preferences)
                }.toggleStyle(.checkbox).disabled(controller.running)
            }
            Text(controller.memoryOnly ? "Only memory is considered. Skills, plugins, preferences, chats and projects stay untouched." : "Uses saved sign-ins locally. No Claude chat or model calls. Memory, chats and projects stay untouched.")
                .font(.caption).foregroundStyle(.secondary)
            if controller.memoryOnly {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preview is required before import.").font(.callout.weight(.semibold))
                    Text("Imports missing account-memory topics and tracked source updates. Existing topics are initially retained. Claude may use allowance and rewrite or omit facts. Imports need review; project memory is excluded.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
            } else {
                Text("Source wins for supported items; destination-only items stay. Privacy, network and computer permissions, connectors and local app preferences are excluded.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack(alignment: .top) {
                if controller.running { ProgressView().controlSize(.small) }
                Text(controller.status).font(.callout.weight(.medium)).textSelection(.enabled)
            }
            ScrollView {
                Text(controller.detail.isEmpty ? (controller.memoryOnly ? "Preview lists the candidate memory topics. A private backup is saved before import." : "A private backup is saved before changes. Every completed change is checked by reading it back.") : controller.detail)
                    .font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
            .frame(minHeight: 130, maxHeight: .infinity)
            if controller.memoryOnly && controller.pendingMemoryExists {
                VStack(alignment: .leading, spacing: 7) {
                    Text("A previous memory request needs review.").font(.caption.weight(.semibold))
                    HStack {
                        Button("Check Status") { controller.checkMemoryRequestStatus() }
                        if let pending = controller.pendingMemoryImport, pending.status != "rejected" {
                            Button("Mark Reviewed…") { controller.reviewMemoryRequest(true) }
                        }
                        Button("Allow Retry…") { controller.reviewMemoryRequest(false) }
                    }.controlSize(.small).disabled(controller.running)
                }
            }
            HStack {
                if let folder = controller.reportFolder { Button("Show Backup & Report") { NSWorkspace.shared.open(folder) } }
                Spacer()
                if controller.running {
                    Button("Stop") { controller.cancel() }
                } else {
                    Button("Preview") { controller.start(previewOnly: true) }.disabled(!controller.valid)
                    Button(controller.memoryOnly ? "Sync Memory Now" : "Sync Now") { controller.start(previewOnly: false) }.disabled(!controller.canSync)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 570, height: controller.memoryOnly ? 650 : 650)
        .onAppear { controller.reloadMemoryRequest() }
    }
    private func accountPicker(_ label: String, selection: Binding<UUID>) -> some View {
        HStack {
            Text(label).frame(width: 38, alignment: .leading)
            Picker(label, selection: selection) {
                ForEach(controller.model.state.profiles) { p in Text(p.email ?? p.name).tag(p.id) }
            }.labelsHidden().frame(maxWidth: .infinity)
        }
    }
}
