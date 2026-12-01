// Claude Duo panel — Meterly-style layout: header, accounts, in-panel Settings page, glass footer.
import AppKit
import SwiftUI

enum PanelPage { case accounts, settings, prompts }

struct PanelView: View {
    @EnvironmentObject var model: AppModel
    @State private var page: PanelPage

    init(initialPage: PanelPage = .accounts) { _page = State(initialValue: initialPage) }

    /// Room left for scrolling content after header/footer, from the real screen height.
    private var maxContent: CGFloat {
        max(260, (NSScreen.main?.visibleFrame.height ?? 900) - 190)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Duo.gap) {
            if page == .accounts {
                PanelHeader(page: $page)
                AccountsPage(maxHeight: maxContent)
                PanelFooter()
            } else if page == .prompts {
                PromptsPage(page: $page, maxHeight: maxContent + 20)
            } else {
                SettingsPage(page: $page, maxHeight: maxContent + 40)
            }
        }
        .padding(Duo.outer)
        .frame(width: Duo.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.duoGlass, model.state.settings.useGlass)
        .transaction { $0.animation = nil }
    }
}

// MARK: - Header

private struct PanelHeader: View {
    @EnvironmentObject var model: AppModel
    @Binding var page: PanelPage

    private var status: String {
        if let busy = model.busy { return busy }
        if model.state.settings.parallelDesktops { return "\(model.runningDesktops.count) open · Separate desktops" }
        if model.state.profiles.contains(where: { $0.lastError != nil }) { return "Needs attention" }
        if let t = model.lastRefresh { return "Updated \(t.formatted(date: .omitted, time: .shortened))" }
        return "Loading usage…"
    }
    private var dotColor: Color {
        model.state.profiles.contains(where: { $0.lastError != nil }) ? Duo.warning : .green
    }

    var body: some View {
        HStack(spacing: 10) {
            DuoMark(size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(Brand.name).font(.system(size: 15, weight: .bold))
                HStack(spacing: 4) {
                    if model.busy != nil { ProgressView().controlSize(.mini).frame(width: 14, height: 14) }
                    else { LiveDot(color: dotColor) }
                    Text(status).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        .lineLimit(1).monospacedDigit()
                }
            }
            Spacer(minLength: 6)
            CircleButton(symbol: "arrow.clockwise", help: "Refresh usage") { Task { await model.refreshAll() } }
                .disabled(model.busy != nil)
            CircleButton(symbol: "text.quote", help: "Prompt library") { page = .prompts }
            CircleButton(symbol: "gearshape", help: "Settings") { page = .settings }
        }
    }
}

// MARK: - Accounts

private struct AccountsPage: View {
    @EnvironmentObject var model: AppModel
    let maxHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: Duo.gap) {
            if model.state.settings.showClaudeStatus, let status = model.claudeStatus, status.hasProblem {
                StatusBanner(status: status)
            }
            if !model.permissions.isEmpty && (model.state.profiles.isEmpty || model.permissions.contains { $0.problem != nil }) {
                PermissionsCard()
            }
            if model.state.profiles.isEmpty {
                EmptyState()
            } else {
                MeasuredScroll(maxHeight: maxHeight, measure: !model.isSnapshot) {
                    VStack(spacing: 8) {
                        ForEach(model.state.profiles) { AccountCard(profile: $0) }
                    }
                }
            }
        }
    }
}

struct Avatar: View {
    let name: String
    var tint: Color? = nil
    private var initials: String {
        let parts = name.split(separator: " ").prefix(2).compactMap(\.first)
        return parts.isEmpty ? "?" : String(parts).uppercased()
    }
    private var hue: Double { Double(name.unicodeScalars.reduce(7) { ($0 * 31 + Int($1.value)) % 997 } % 360) / 360 }

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [tint ?? Color(hue: hue, saturation: 0.42, brightness: 0.88),
                                          tint?.opacity(0.75) ?? Color(hue: hue, saturation: 0.62, brightness: 0.66)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 30, height: 30)
            .overlay(Text(initials).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.white))
            .accessibilityHidden(true)
    }
}

struct AccountCard: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile
    @State private var hovering = false

    private var parallel: Bool { model.state.settings.parallelDesktops }
    private var isActive: Bool { model.state.activeId == profile.id }
    private var running: Bool { model.runningDesktops.contains(profile.id) }
    private var options: DesktopOptions { profile.desktop ?? DesktopOptions() }
    private var accountColor: Color { Color(nsColor: options.color.nsColor) }
    private var highlighted: Bool { parallel ? running : isActive }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Avatar(name: profile.displayName, tint: parallel ? accountColor : nil)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(profile.displayName).font(.system(size: 13.5, weight: .semibold)).lineLimit(1).help(profile.name)
                        if isActive && !parallel { badge("Active", .green) }
                        if parallel && running { badge("Running", accountColor) }
                    }
                    Text(profile.email ?? "Waiting for sign-in…")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if parallel {
                    CapsuleButton(title: running ? "Focus" : "Open", prominent: !running, tint: accountColor) { model.openDesktop(profile.id) }
                        .disabled(model.busy != nil)
                } else if !isActive {
                    CapsuleButton(title: "Switch", prominent: true) { model.promptSwitch(profile.id) }
                        .disabled(model.busy != nil)
                }
                Button { PopMenu.show(menuItems) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("More").accessibilityLabel("More actions for \(profile.displayName)")
                .opacity(hovering ? 1 : 0.6)
            }

            if parallel {
                HStack(spacing: 6) {
                    Circle().fill(accountColor).frame(width: 6, height: 6)
                    Text("\(options.appearance.title) theme")
                    Spacer()
                    Button("Customize") { DesktopSettingsWindow.show(model: model, id: profile.id) }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                }
                .font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
            }

            if let u = profile.usage {
                HStack(spacing: 8) {
                    UsageTile(title: "5-hour", symbol: "clock.fill", base: Duo.teal, value: u.fh, reset: u.fiveHourResets)
                    UsageTile(title: "Weekly", symbol: "calendar", base: Duo.violet, value: u.sd, reset: u.sevenDayResets)
                }
                if u.cached {
                    Text("Cached · \(u.fetchedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            } else if profile.lastError == nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading usage…").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            if let err = profile.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Duo.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .glassCard()
        .overlay(RoundedRectangle(cornerRadius: Duo.cardRadius, style: .continuous)
            .strokeBorder(Color.primary.opacity(highlighted ? 0.14 : 0), lineWidth: 0.75))
        .onHover { hovering = $0 }
    }

    /// Quiet status pill: coloured dot + neutral label, like system status chips.
    private func badge(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(text).font(.system(size: 10, weight: .semibold))
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .foregroundStyle(.secondary)
    }

    private var menuItems: [PopMenu.Item] {
        var items: [PopMenu.Item] = [PopMenu.Item.choice("Rename…") { model.promptRename(profile.id) }]
        if parallel {
            items += [
                PopMenu.Item.choice("Appearance & Browser…") { DesktopSettingsWindow.show(model: model, id: profile.id) },
                PopMenu.Item.choice("Open Chrome Profile") { model.openAccountChrome(profile.id, setup: false) },
                PopMenu.Item.choice("Show Desktop Data in Finder") { NSWorkspace.shared.activateFileViewerSelecting([DesktopStore.dataDirectory(profile.id)]) },
                PopMenu.Item.choice("Quit This Desktop", enabled: running) { DesktopStore.application(profile.id)?.terminate() },
            ]
        }
        items += [
            PopMenu.Item.choice("Show Saved Login in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.profileDir(profile.id)]) },
            .separator,
            PopMenu.Item.choice("Remove…", enabled: !isActive && !parallel) { model.promptRemove(profile.id) },
        ]
        return items
    }
}

/// Meterly ValueTile: badge + title, big rounded value, reset time, thin progress bar.
struct UsageTile: View {
    let title: String
    let symbol: String
    let base: Color
    let value: Double
    let reset: Date?

    var body: some View {
        let color = Duo.level(value, base: base)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(base).frame(width: 18, height: 18)
                    .overlay(Image(systemName: symbol).font(.system(size: 9, weight: .black)).foregroundStyle(.white))
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(Int(value.rounded()))").font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(value >= 70 ? color : .primary)
                Text("%").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if reset != nil {
                    Text(resetText(reset)).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.tertiary)
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.6)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule().fill(color).frame(width: value > 0 ? max(4, g.size.width * min(value, 100) / 100) : 0)
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.045)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) usage \(Int(value.rounded())) percent" + (reset.map { _ in ", resets \(resetText(reset))" } ?? ""))
    }
}

struct PermissionsCard: View {
    @EnvironmentObject var model: AppModel
    private var chromeBlocked: Bool { model.permissions.contains { $0.name == "Chrome data" && $0.problem != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Permissions").font(.system(size: 13, weight: .semibold))
            ForEach(model.permissions) { check in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: check.problem == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 12)).foregroundStyle(check.problem == nil ? Color.green : Duo.warning)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(check.name).font(.system(size: 12, weight: .medium))
                        Text(check.problem ?? check.purpose).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if model.permissions.contains(where: { $0.problem != nil }) {
                HStack(spacing: 6) {
                    if chromeBlocked { CapsuleButton(title: "Grant Access", prominent: true) { AccessHelper.show(model: model) } }
                    CapsuleButton(title: "Try Again", prominent: !chromeBlocked) { Task { await model.checkPermissions() } }
                }
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }
}

struct EmptyState: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: "person.2.circle").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
            Text("Add your first account").font(.system(size: 13, weight: .semibold))
            Text("Save the account signed in to Claude now, then add the others.")
                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            CapsuleButton(title: "Import Current Login", prominent: true) { model.promptImport() }.padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18).padding(.horizontal, 14)
        .glassCard()
    }
}

// MARK: - Footer

private struct PanelFooter: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 6) {
            CapsuleButton(title: "Add Account", symbol: "plus") { model.promptAdd() }
                .disabled(model.busy != nil || (model.state.activeId == nil && !model.state.settings.parallelDesktops))
            if model.state.settings.parallelDesktops {
                CapsuleButton(title: "Open All", symbol: "rectangle.stack") { model.openAllDesktops() }
                    .disabled(model.busy != nil)
            }
            Spacer()
            CapsuleButton(title: "Quit", symbol: "power") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
                .help("Quit Claude Duo (⌘Q)")
        }
    }
}

// MARK: - Settings page

private struct SettingsPage: View {
    @EnvironmentObject var model: AppModel
    @Binding var page: PanelPage
    let maxHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: Duo.gap) {
            HStack(spacing: 10) {
                CircleButton(symbol: "chevron.left", help: "Back") { page = .accounts }
                    .keyboardShortcut(.cancelAction)
                Text("Settings").font(.system(size: 15, weight: .bold))
                Spacer()
            }
            MeasuredScroll(maxHeight: maxHeight, measure: !model.isSnapshot) {
                SettingsList().padding(.bottom, 2)
            }
            HStack {
                Text("\(Brand.name) \(Brand.version) · MARB DEV")
                Spacer()
                Link("marb.dev", destination: Brand.website)
            }
            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }
    }
}

private struct SettingsList: View {
    @EnvironmentObject var model: AppModel
    private var s: Settings { model.state.settings }
    private var chromeProfiles: [(dir: String, name: String)] {
        model.isSnapshot ? [("Default", "Personal Chrome")] : ChromeExtension.profiles()
    }
    private func binding<T>(_ key: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { model.state.settings[keyPath: key] }, set: { model.state.settings[keyPath: key] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsGroup(title: "Workspace") {
                ToggleRow(icon: "rectangle.on.rectangle", title: "Separate desktops",
                          isOn: Binding(get: { s.parallelDesktops }, set: { _ in model.promptDesktopMode() }))
                    .disabled(model.busy != nil)
            }

            if !s.parallelDesktops {
                SettingsGroup(title: "Account switching") {
                    MenuRow(icon: "arrow.left.arrow.right", title: "Auto-switch", value: s.mode.rawValue.capitalized) {
                        SwitchMode.allCases.map { mode -> PopMenu.Item in
                            PopMenu.Item.choice(mode.rawValue.capitalized, checked: s.mode == mode) { model.state.settings.mode = mode }
                        }
                    }
                    RowDivider()
                    MenuRow(icon: "gauge.with.dots.needle.67percent", title: "Switch at 5-hour usage", value: "\(Int(s.threshold))%") {
                        stride(from: 50, through: 100, by: 5).map { pct -> PopMenu.Item in
                            PopMenu.Item.choice("\(pct)%", checked: Int(s.threshold) == pct) { model.state.settings.threshold = Double(pct) }
                        }
                    }
                    .disabled(s.mode == .off)
                }

                SettingsGroup(title: "Local sessions") {
                    ToggleRow(icon: "tray.full", title: "Share Code & Cowork sessions", isOn: binding(\.shareSessions))
                    RowDivider()
                    ToggleRow(icon: "calendar.badge.clock", title: "Share scheduled tasks", isOn: binding(\.shareScheduledTasks))
                        .disabled(!s.shareSessions)
                    RowDivider()
                    ButtonRow(icon: "arrow.triangle.2.circlepath", title: "Sync sessions", button: "Sync Now") { model.promptSyncNow() }
                        .disabled(model.busy != nil || !s.shareSessions)
                }

                SettingsGroup(title: "Chrome") {
                    ToggleRow(icon: "globe", title: "Switch extension account", isOn: Binding(get: { s.switchChromeExtension }, set: { on in
                        if on && model.state.settings.chromeProfileDir == nil {
                            model.state.settings.chromeProfileDir = ChromeExtension.suggestedProfile()
                        }
                        model.state.settings.switchChromeExtension = on
                        if on && !AccessHelper.chromeReadable { AccessHelper.show(model: model) }
                        Task { await model.checkPermissions() }
                    }))
                    if s.switchChromeExtension {
                        RowDivider()
                        let current = s.chromeProfileDir ?? ChromeExtension.suggestedProfile()
                        MenuRow(icon: "person.crop.square", title: "Chrome profile",
                                value: chromeProfiles.first { $0.dir == current }?.name ?? current ?? "Choose") {
                            chromeProfiles.map { profile -> PopMenu.Item in
                                PopMenu.Item.choice(profile.name, checked: profile.dir == current) { model.state.settings.chromeProfileDir = profile.dir }
                            }
                        }
                    }
                }
            }

            SettingsGroup(title: "Menu bar") {
                MenuRow(icon: "menubar.rectangle", title: "Show", value: s.menuBarStyle.title) {
                    MenuBarStyle.allCases.map { style -> PopMenu.Item in
                        PopMenu.Item.choice(style.title, checked: s.menuBarStyle == style) { model.state.settings.menuBarStyle = style }
                    }
                }
                RowDivider()
                ToggleRow(icon: "eye.slash", title: "Hide Claude’s menu bar icon",
                          isOn: Binding(get: { s.hideClaudeMenuBar }, set: { model.applyClaudeMenuBarPreference($0) }))
                RowDivider()
                ToggleRow(icon: "exclamationmark.circle", title: "Claude status dot",
                          isOn: Binding(get: { s.showClaudeStatus }, set: { on in
                              model.state.settings.showClaudeStatus = on
                              Task { await model.refreshClaudeStatus() }
                          }))
                if let message = model.claudeMenuBarStatus {
                    RowDivider()
                    HStack(spacing: 8) {
                        Text(message).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if !s.parallelDesktops {
                            CapsuleButton(title: "Restart Claude…") { model.promptRestartClaudeForMenuBar() }
                                .disabled(model.busy != nil)
                        }
                    }
                    .padding(.leading, 40).padding(.trailing, 11).padding(.vertical, 7)
                }
            }

            SettingsGroup(title: "Notifications") {
                MenuRow(icon: "bell.badge", title: "Limit reset alert", value: s.resetAlerts.title) {
                    [PopMenu.Item.header("Notify when the 5-hour limit resets")] + ResetAlerts.allCases.map { mode -> PopMenu.Item in
                        PopMenu.Item.choice(mode.title, checked: s.resetAlerts == mode) {
                            model.state.settings.resetAlerts = mode
                            ResetNotifier.requestAuthorization(for: mode)
                            ResetNotifier.schedule(profiles: model.state.profiles, mode: mode)
                        }
                    }
                }
            }

            SettingsGroup(title: "Five-hour session") {
                MenuRow(icon: "paperplane", title: "Start after limit resets",
                        value: model.state.profiles.first { $0.id == s.sessionRestartProfile }?.displayName ?? "Off") {
                    [PopMenu.Item.choice("Off", checked: s.sessionRestartProfile == nil) {
                        model.setSessionRestartProfile(nil)
                    }] + model.state.profiles.map { profile in
                        PopMenu.Item.choice(profile.displayName, checked: s.sessionRestartProfile == profile.id) {
                            if s.sessionRestartProfile != profile.id { model.setSessionRestartProfile(profile.id) }
                        }
                    }
                }
                if let status = model.sessionRestartStatus {
                    RowDivider()
                    Text(status)
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 11).padding(.vertical, 7)
                }
            }

            SettingsGroup(title: "Sync across accounts") {
                ButtonRow(icon: "slider.horizontal.3", title: "Skills, plugins & preferences", button: "Sync…") {
                    SettingsSyncWindow.show(model: model)
                }
                .disabled(model.busy != nil || model.state.profiles.count < 2)
                RowDivider()
                ButtonRow(icon: "brain", title: "Memory", button: "Sync…") {
                    SettingsSyncWindow.show(model: model, memoryOnly: true)
                }
                .disabled(model.busy != nil || model.state.profiles.count < 2)
            }

            SettingsGroup(title: "General") {
                ToggleRow(icon: "sparkles", title: "Glass appearance", isOn: binding(\.useGlass))
                RowDivider()
                ToggleRow(icon: "power", title: "Launch at login",
                          isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                RowDivider()
                ButtonRow(icon: "square.and.arrow.up", title: "Back up settings", button: "Export…") { model.exportSettings() }
                RowDivider()
                ButtonRow(icon: "square.and.arrow.down", title: "Restore settings", button: "Import…") { model.importSettings() }
                    .disabled(model.busy != nil)
                RowDivider()
                LinkRow(icon: "info.circle", title: "About Claude Duo") { AboutDuo.show() }
            }
        }
    }
}
