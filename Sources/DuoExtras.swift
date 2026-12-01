// Claude Duo 0.5.0 extras: Claude status light, prompt library, settings backup.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Claude status (status.claude.com)

struct ClaudeStatus: Equatable {
    enum Level: Equatable { case ok, degraded, outage }
    var level: Level
    var title: String
    var detail: String?
    var checkedAt = Date()
    var hasProblem: Bool { level != .ok }
}

enum ClaudeStatusClient {
    static let page = URL(string: "https://status.claude.com")!
    static let summary = URL(string: "https://status.claude.com/api/v2/summary.json")!

    private struct Summary: Decodable {
        struct Status: Decodable { let indicator: String; let description: String }
        struct Component: Decodable { let name: String; let status: String }
        struct Incident: Decodable { let name: String; let status: String? }
        let status: Status
        let components: [Component]?
        let incidents: [Incident]?
    }

    /// nil when the status page can't be reached (offline etc.) — never shown as a problem.
    static func fetch() async -> ClaudeStatus? {
        var request = URLRequest(url: summary, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let result = try? await URLSession.shared.data(for: request),
              (result.1 as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(Summary.self, from: result.0) else { return nil }
        return evaluate(s)
    }

    private static func evaluate(_ s: Summary) -> ClaudeStatus {
        // Only the parts Claude Desktop users feel: claude.ai and Claude Code.
        let relevant = (s.components ?? []).filter {
            let n = $0.name.lowercased()
            return n.contains("claude.ai") || n.contains("claude code")
        }
        var level = ClaudeStatus.Level.ok
        var broken: [String] = []
        if relevant.isEmpty {
            switch s.status.indicator {
            case "minor": level = .degraded
            case "major", "critical": level = .outage
            default: level = .ok
            }
        } else {
            for c in relevant {
                switch c.status {
                case "partial_outage", "major_outage": level = .outage; broken.append(c.name)
                case "degraded_performance", "under_maintenance":
                    if level == .ok { level = .degraded }
                    broken.append(c.name)
                default: break
                }
            }
        }
        let open = (s.incidents ?? []).filter { ($0.status ?? "") != "resolved" && ($0.status ?? "") != "postmortem" }
        let title: String
        switch level {
        case .ok: title = "All systems normal"
        case .degraded: title = broken.isEmpty ? "Claude is slow right now" : "\(broken.joined(separator: ", ")) degraded"
        case .outage: title = broken.isEmpty ? "Claude is having an outage" : "\(broken.joined(separator: ", ")) outage"
        }
        return ClaudeStatus(level: level, title: title, detail: open.first?.name ?? (level == .ok ? nil : s.status.description))
    }
}

// MARK: - Prompt library

struct SavedPrompt: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var text: String
    var updatedAt = Date()
}

enum PromptStore {
    static var url: URL { Paths.support.appendingPathComponent("prompts.json") }

    static func load() -> [SavedPrompt] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder.app.decode([SavedPrompt].self, from: data)) ?? []
    }

    static func save(_ prompts: [SavedPrompt]) {
        try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.app.encode(prompts) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Settings backup

/// What a backup holds. No logins: they're encrypted with this Mac's Keychain key and can't move.
struct DuoBackup: Codable {
    struct AccountPrefs: Codable {
        var id: UUID
        var email: String?
        var name: String
        var desktop: DesktopOptions?
    }
    var format = 1
    var app = Brand.name
    var version = Brand.version
    var createdAt = Date()
    var settings: Settings
    var prompts: [SavedPrompt]
    var accounts: [AccountPrefs]

    static let supportedFormats: Set<Int> = [1]

    /// Only the identity fields, read before anything else so unrelated JSON is never decoded as settings.
    private struct Header: Decodable { let app: String?; let format: Int? }

    enum Check: Equatable { case ok, notDuo, unsupported(Int) }

    /// Accepts only Claude Duo backups in a format this version understands.
    static func check(_ data: Data) -> Check {
        guard let header = try? JSONDecoder().decode(Header.self, from: data),
              header.app == Brand.name, let format = header.format else { return .notDuo }
        return supportedFormats.contains(format) ? .ok : .unsupported(format)
    }

    /// Writes `data` so the file is owner-only (0600) from the moment it exists, then moves it into place.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw AppError("Couldn’t create the backup file (errno \(errno)).") }
        var ok = false
        defer { if !ok { Darwin.unlink(tmp.path) } }
        let written = data.withUnsafeBytes { buffer -> Int in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n <= 0 { return -1 }
                offset += n
            }
            return offset
        }
        let synced = Darwin.fsync(fd) == 0
        Darwin.close(fd)
        guard written == data.count, synced else { throw AppError("Couldn’t write the backup file.") }
        guard Darwin.rename(tmp.path, url.path) == 0 else { throw AppError("Couldn’t save the backup file (errno \(errno)).") }
        ok = true
        Darwin.chmod(url.path, 0o600)
    }
}

// MARK: - Model actions

extension AppModel {
    func refreshClaudeStatus() async {
        guard state.settings.showClaudeStatus, !isSnapshot else { claudeStatus = nil; return }
        let status = await ClaudeStatusClient.fetch()
        // The setting may have been turned off while the request was in flight: never bring the dot back.
        guard state.settings.showClaudeStatus else { claudeStatus = nil; return }
        if let status { claudeStatus = status }
        else if let old = claudeStatus, Date().timeIntervalSince(old.checkedAt) > 15 * 60 { claudeStatus = nil }
    }

    func savePrompt(_ prompt: SavedPrompt) {
        var p = prompt
        p.updatedAt = Date()
        if let i = prompts.firstIndex(where: { $0.id == p.id }) { prompts[i] = p } else { prompts.insert(p, at: 0) }
        PromptStore.save(prompts)
    }

    func deletePrompt(_ prompt: SavedPrompt) {
        guard confirm("Delete “\(prompt.title)”?", "This prompt will be removed from your library.", ok: "Delete") else { return }
        prompts.removeAll { $0.id == prompt.id }
        PromptStore.save(prompts)
    }

    func copyPrompt(_ prompt: SavedPrompt) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt.text, forType: .string)
    }

    /// Copies, then brings Claude forward so ⌘V pastes it straight into the chat box.
    /// With separate desktops it opens `profile`'s own desktop; with no clear profile it asks which one first.
    func copyPromptAndOpenClaude(_ prompt: SavedPrompt, profile: UUID? = nil) {
        guard state.settings.parallelDesktops else {
            copyPrompt(prompt)
            if let app = ClaudeDesktop.running.first { app.activate(options: [.activateAllWindows]) } else { ClaudeDesktop.launch() }
            return
        }
        let target: UUID?
        if let profile, state.profiles.contains(where: { $0.id == profile }) { target = profile }
        else if state.profiles.count == 1 { target = state.profiles[0].id }
        else { target = askPromptProfile(prompt) }
        guard let target else { return }
        copyPrompt(prompt)
        openDesktop(target)
    }

    /// Separate desktops only: which account's Claude should get the prompt. nil = cancelled.
    private func askPromptProfile(_ prompt: SavedPrompt) -> UUID? {
        guard !state.profiles.isEmpty else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Open which Claude?"
        a.informativeText = "“\(prompt.title)” will be copied, then that account’s Claude opens so you can paste it."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        for p in state.profiles {
            popup.addItem(withTitle: p.displayName + (runningDesktops.contains(p.id) ? "  (open)" : ""))
        }
        a.accessoryView = popup
        a.addButton(withTitle: "Copy & Open")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let i = popup.indexOfSelectedItem
        return state.profiles.indices.contains(i) ? state.profiles[i].id : nil
    }

    func exportSettings() {
        var portableSettings = state.settings
        portableSettings.sessionRestartProfile = nil
        let backup = DuoBackup(
            settings: portableSettings,
            prompts: prompts,
            accounts: state.profiles.map { .init(id: $0.id, email: $0.email, name: $0.name, desktop: $0.desktop) })
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let day = Date().formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "Claude Duo Backup \(day).json"
        panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try DuoBackup.writePrivate(try JSONEncoder.app.encode(backup), to: url)
            alert("Backup saved", "Settings, \(prompts.count) prompt(s) and \(backup.accounts.count) account name(s) were saved. Logins aren’t included — sign in again after restoring on a new Mac.\n\nThe file contains your prompt text and account emails and is readable only by you. Keep it private.")
        } catch {
            alert("Couldn’t save the backup", error.localizedDescription)
        }
    }

    func importSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url) else {
            alert("Couldn’t open the file", "This file couldn’t be read. Nothing was changed.")
            return
        }
        switch DuoBackup.check(data) {
        case .ok: break
        case .notDuo:
            alert("Not a Claude Duo backup", "This file isn’t a Claude Duo settings backup. Nothing was changed.")
            return
        case .unsupported(let format):
            alert("Backup format not supported", "This backup uses format \(format), which Claude Duo \(Brand.version) can’t read. Update Claude Duo and try again. Nothing was changed.")
            return
        }
        guard let backup = try? JSONDecoder.app.decode(DuoBackup.self, from: data) else {
            alert("Backup is damaged", "This Claude Duo backup couldn’t be read. Nothing was changed.")
            return
        }
        let when = backup.createdAt.formatted(date: .abbreviated, time: .shortened)
        guard confirm("Restore settings from \(when)?",
                      "Your current settings are replaced. Prompts are merged and account names are restored for matching accounts. Logins are not changed.",
                      ok: "Restore") else { return }

        var settings = backup.settings
        // Machine-specific: keep this Mac's values.
        settings.parallelDesktops = state.settings.parallelDesktops
        settings.chromeProfileDir = state.settings.chromeProfileDir
        settings.sessionRestartProfile = state.settings.sessionRestartProfile
        state.settings = settings

        var added = 0
        for p in backup.prompts {
            if let i = prompts.firstIndex(where: { $0.id == p.id }) { prompts[i] = p } else { prompts.append(p); added += 1 }
        }
        PromptStore.save(prompts)

        var matched = 0
        for a in backup.accounts {
            guard let i = state.profiles.firstIndex(where: { $0.id == a.id || (a.email != nil && $0.email == a.email) }) else { continue }
            state.profiles[i].name = a.name
            if a.desktop != nil { state.profiles[i].desktop = a.desktop }
            matched += 1
        }

        applyClaudeMenuBarPreference()
        ResetNotifier.requestAuthorization(for: state.settings.resetAlerts)
        ResetNotifier.schedule(profiles: state.profiles, mode: state.settings.resetAlerts)
        Task {
            await checkPermissions()
            await refreshClaudeStatus()
        }
        alert("Settings restored", "Settings applied, \(added) new prompt(s) added, \(matched) account(s) matched.")
    }
}

// MARK: - Status banner

struct StatusBanner: View {
    let status: ClaudeStatus
    var body: some View {
        HStack(spacing: 9) {
            LiveDot(color: status.level == .outage ? Duo.critical : Duo.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.level == .outage ? "Claude is having issues" : "Claude is degraded")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(status.detail ?? status.title)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 6)
            CapsuleButton(title: "Details") { NSWorkspace.shared.open(ClaudeStatusClient.page) }
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .glassCard()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Prompts page

struct PromptsPage: View {
    @EnvironmentObject var model: AppModel
    @Binding var page: PanelPage
    let maxHeight: CGFloat
    @State private var editing: SavedPrompt?
    @State private var copied: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: Duo.gap) {
            HStack(spacing: 10) {
                CircleButton(symbol: "chevron.left", help: "Back") {
                    if editing != nil { editing = nil } else { page = .accounts }
                }
                .keyboardShortcut(.cancelAction)
                Text(editing == nil ? "Prompts" : (model.prompts.contains { $0.id == editing?.id } ? "Edit prompt" : "New prompt"))
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                if editing == nil {
                    CircleButton(symbol: "plus", help: "New prompt") { editing = SavedPrompt(title: "", text: "") }
                }
            }
            if let draft = editing {
                PromptEditor(prompt: draft, onCancel: { editing = nil }) { saved in
                    model.savePrompt(saved)
                    editing = nil
                }
                .id(draft.id)
            } else if model.prompts.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "text.quote").font(.system(size: 22, weight: .semibold)).foregroundStyle(.secondary)
                    Text("No saved prompts").font(.system(size: 13, weight: .semibold))
                    Text("Save prompts you use often, then copy one with a click.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    CapsuleButton(title: "New Prompt", symbol: "plus", prominent: true) { editing = SavedPrompt(title: "", text: "") }
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18).padding(.horizontal, 14)
                .glassCard()
            } else {
                MeasuredScroll(maxHeight: maxHeight, measure: !model.isSnapshot) {
                    VStack(spacing: 0) {
                        ForEach(Array(model.prompts.enumerated()), id: \.element.id) { index, prompt in
                            if index > 0 { RowDivider() }
                            PromptRow(prompt: prompt, copied: copied == prompt.id,
                                      onCopy: { copy(prompt) },
                                      onEdit: { editing = prompt })
                        }
                    }
                    .padding(.vertical, 3)
                    .glassCard()
                }
                Text("Click a prompt to copy it · ⋯ for more")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
    }

    private func copy(_ prompt: SavedPrompt) {
        model.copyPrompt(prompt)
        copied = prompt.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == prompt.id { copied = nil } }
    }
}

private struct PromptRow: View {
    @EnvironmentObject var model: AppModel
    let prompt: SavedPrompt
    let copied: Bool
    let onCopy: () -> Void
    let onEdit: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Button(action: onCopy) {
                HStack(spacing: 9) {
                    Image(systemName: copied ? "checkmark" : "text.quote")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(prompt.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        Text(copied ? "Copied" : prompt.text.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy prompt")
            Button {
                var items = [PopMenu.Item.choice("Copy") { onCopy() }]
                if model.state.settings.parallelDesktops && model.state.profiles.count > 1 {
                    // Separate desktops: name the account, so the prompt never lands in an unexpected one.
                    items.append(.separator)
                    items.append(.header("Copy & Open in"))
                    for p in model.state.profiles {
                        let open = model.runningDesktops.contains(p.id) ? " (open)" : ""
                        items.append(PopMenu.Item.choice(p.displayName + open) { model.copyPromptAndOpenClaude(prompt, profile: p.id) })
                    }
                } else {
                    items.append(PopMenu.Item.choice("Copy & Open Claude") { model.copyPromptAndOpenClaude(prompt) })
                }
                PopMenu.show(items + [
                    .separator,
                    PopMenu.Item.choice("Edit…") { onEdit() },
                    PopMenu.Item.choice("Delete…") { model.deletePrompt(prompt) },
                ])
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("More")
        }
        .padding(.horizontal, 11).frame(minHeight: 40)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.07 : 0)).padding(.horizontal, 3))
        .onHover { hovering = $0 }
    }
}

private struct PromptEditor: View {
    @State var prompt: SavedPrompt
    let onCancel: () -> Void
    let onSave: (SavedPrompt) -> Void

    private var valid: Bool {
        !prompt.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                TextField("Title", text: $prompt.title)
                    .textFieldStyle(.plain).font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 11).frame(height: 32)
                RowDivider()
                ZStack(alignment: .topLeading) {
                    if prompt.text.isEmpty {
                        Text("Prompt text").font(.system(size: 12)).foregroundStyle(.tertiary)
                            .padding(.horizontal, 12).padding(.top, 8)
                    }
                    TextEditor(text: $prompt.text)
                        .font(.system(size: 12))
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 7).padding(.vertical, 6)
                }
                .frame(height: 180)
            }
            .glassCard()
            HStack {
                Spacer()
                CapsuleButton(title: "Cancel", action: onCancel)
                CapsuleButton(title: "Save", prominent: true) {
                    var p = prompt
                    p.title = p.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(p)
                }
                .disabled(!valid)
            }
        }
    }
}
