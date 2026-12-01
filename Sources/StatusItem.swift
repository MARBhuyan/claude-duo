// Menu-bar item, popover shell and 5-hour reset notifications.
import AppKit
import Combine
import SwiftUI
import UserNotifications

// MARK: - App delegate (NSStatusItem + NSPopover, like Meterly/Glowly)

@MainActor
final class DuoAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private let renderer = MenuBarRenderer()
    private var cancellables = Set<AnyCancellable>()
    private var tick: Timer?
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "ClaudeDuoStatusItem"
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("Claude Duo")
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                Task { @MainActor in self?.redraw() }
            }
        }

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let host = NSHostingController(rootView: PanelView().environmentObject(model))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.redraw() } }
            .store(in: &cancellables)
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.redraw() }
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        ResetNotifier.registerCategory()
        ResetNotifier.requestAuthorization(for: model.state.settings.resetAlerts)
        redraw()
    }

    private func redraw() {
        guard let button = item?.button else { return }
        let image = renderer.render(model: model, appearance: button.effectiveAppearance)
        if button.image !== image { button.image = image }
        button.toolTip = renderer.tooltip(model: model)
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown { popover.performClose(sender); return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        sender.highlight(true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        item.button?.highlight(false)
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let profile = (response.notification.request.content.userInfo["profile"] as? String).flatMap(UUID.init(uuidString:))
        let tapped = response.actionIdentifier == ResetNotifier.openAction || response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if tapped, let profile { self.openClaude(for: profile) }
            completionHandler()
        }
    }

    /// Opens the account the alert was about. Switching still asks first, as everywhere else.
    private func openClaude(for id: UUID) {
        // An alert for an account that has since been removed must not open (or switch to) another one.
        guard model.state.profiles.contains(where: { $0.id == id }) else {
            ResetNotifier.cancel(id)
            return
        }
        if model.state.settings.parallelDesktops { model.openDesktop(id); return }
        if model.state.activeId == id || model.state.profiles.count < 2 { ClaudeDesktop.launch(); return }
        model.promptSwitch(id)
    }
}

// MARK: - Menu-bar renderer

/// One template NSImage, 22 pt tall: a usage ring (optionally a weekly inner ring) plus the number.
@MainActor
final class MenuBarRenderer {
    private var textWidth: CGFloat = 0
    private var narrowerSince: Date?
    private var lastKey = ""
    private var lastImage: NSImage?

    private static var menuSize: CGFloat { max(14, NSFont.menuBarFont(ofSize: 0).pointSize) }

    func tooltip(model: AppModel) -> String {
        var status = ""
        if model.state.settings.showClaudeStatus, let s = model.claudeStatus, s.hasProblem {
            status = "\n⚠︎ Claude: \(s.detail ?? s.title)"
        }
        guard let u = model.active?.usage else { return Brand.name + status }
        return status.isEmpty ? usageTip(u) : usageTip(u) + status
    }

    private func usageTip(_ u: Usage) -> String {
        "5-hour \(Int(u.fh.rounded()))% · \(resetText(u.fiveHourResets))\nWeekly \(Int(u.sd.rounded()))% · \(resetText(u.sevenDayResets))"
    }

    func render(model: AppModel, appearance: NSAppearance) -> NSImage {
        let settings = model.state.settings
        let usage = model.active?.usage
        let style = settings.parallelDesktops ? MenuBarStyle.session : settings.menuBarStyle
        let session = usage?.fh, weekly = usage?.sd

        let showWeeklyRing = style == .rings && !settings.parallelDesktops

        // Warning colours: orange from 70 %, red from 90 %, per ring. A coloured item cannot be a
        // template image, so it then draws its own neutral ink for the menu bar's light/dark look.
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        func warning(_ value: Double?) -> NSColor? {
            guard !settings.parallelDesktops, let value, value >= 70 else { return nil }
            if value >= 90 {
                return isDark ? NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1) : NSColor(srgbRed: 0.92, green: 0.20, blue: 0.16, alpha: 1)
            }
            return isDark ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1) : NSColor(srgbRed: 0.93, green: 0.50, blue: 0.0, alpha: 1)
        }
        let sessionWarning = warning(session)
        let weeklyWarning = style == .session ? nil : warning(weekly)
        // Claude status light: a red dot blinks in the middle of the ring while status.claude.com reports a problem.
        let statusProblem = settings.showClaudeStatus && (model.claudeStatus?.hasProblem ?? false)
        let blinkOn = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || Int(Date().timeIntervalSince1970) % 2 == 0
        let statusRed = isDark ? NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1) : NSColor(srgbRed: 0.92, green: 0.20, blue: 0.16, alpha: 1)
        let colored = sessionWarning != nil || weeklyWarning != nil || statusProblem
        let ink: NSColor = colored ? (isDark ? .white : NSColor(white: 0, alpha: 0.85)) : .black

        // Text segments: (string, alpha, colour). Template images keep alpha, so the weekly part can be quieter.
        var parts: [(String, CGFloat, NSColor?)] = []
        if settings.parallelDesktops {
            parts = [("\(model.runningDesktops.count) open", 1, nil)]
        } else if let session, let weekly {
            parts = [("\(Int(session.rounded()))%", 1, nil)]
            if style == .both {
                parts.append(("  \(Int(weekly.rounded()))%", weeklyWarning == nil ? 0.55 : 1, weeklyWarning))
            }
            // Rings mode: weekly lives only in the inner ring (it turns orange/red near the limit); no extra "W" text.
        } else {
            parts = [("–", 1, nil)]
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let text = NSMutableAttributedString()
        for (string, alpha, color) in parts {
            text.append(NSAttributedString(string: string, attributes: [
                .font: font, .foregroundColor: (color ?? ink).withAlphaComponent(alpha)]))
        }
        let measured = ceil(text.size().width)

        // Stable width: grow at once, shrink only after 8 s of being narrower.
        let now = Date()
        if measured >= textWidth { textWidth = measured; narrowerSince = nil }
        else if let since = narrowerSince { if now.timeIntervalSince(since) >= 8 { textWidth = measured; narrowerSince = nil } }
        else { narrowerSince = now }

        let key = "\(parts.map(\.0).joined())|\(session ?? -1)|\(weekly ?? -1)|\(showWeeklyRing)|\(statusProblem)|\(blinkOn)|\(textWidth)|\(colored ? (isDark ? "dark" : "light") : "template")"
        if key == lastKey, let lastImage { return lastImage }

        let ring: CGFloat = 16, gap: CGFloat = 4, height: CGFloat = 22
        let reserved = textWidth
        let width = ring + gap + reserved
        let pad = max(0, reserved - measured) // spare width goes on the left; ring and number stay together
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let center = NSPoint(x: pad + ring / 2, y: rect.midY)
            func arc(radius: CGFloat, line: CGFloat, value: Double?, color: NSColor? = nil) {
                let track = NSBezierPath()
                track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
                track.lineWidth = line
                (color ?? ink).withAlphaComponent(color == nil ? 0.28 : 0.32).setStroke()
                track.stroke()
                guard let value, value > 0 else { return }
                let fill = NSBezierPath()
                fill.appendArc(withCenter: center, radius: radius, startAngle: 90,
                               endAngle: 90 - 360 * CGFloat(min(value, 100) / 100), clockwise: true)
                fill.lineWidth = line
                fill.lineCapStyle = .round
                (color ?? ink).setStroke()
                fill.stroke()
            }
            if settings.parallelDesktops {
                arc(radius: 6.6, line: 2, value: nil)
            } else if showWeeklyRing {
                arc(radius: 7, line: 1.8, value: session, color: sessionWarning)
                arc(radius: 3.4, line: 1.8, value: weekly, color: weeklyWarning)
            } else {
                arc(radius: 6.6, line: 2.1, value: session, color: sessionWarning)
            }
            if statusProblem && blinkOn {
                let r: CGFloat = showWeeklyRing && !settings.parallelDesktops ? 1.5 : 2.1
                statusRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)).fill()
            }
            let size = text.size()
            text.draw(at: NSPoint(x: pad + ring + gap,
                                  y: (height - size.height) / 2))
            return true
        }
        image.isTemplate = !colored
        image.accessibilityDescription = tooltip(model: model)
        lastKey = key
        lastImage = image
        return image
    }
}

// MARK: - Reset notifications

/// Local notifications scheduled for the 5-hour reset time. macOS delivers them even if Claude Duo is busy.
@MainActor
enum ResetNotifier {
    static let category = "duo.reset"
    nonisolated static let openAction = "duo.open"

    static func registerCategory() {
        let open = UNNotificationAction(identifier: openAction, title: "Open Claude", options: [.foreground])
        let resetCategory = UNNotificationCategory(identifier: Self.category, actions: [open], intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().setNotificationCategories([resetCategory])
    }

    /// macOS shows its permission prompt only the first time.
    static func requestAuthorization(for mode: ResetAlerts) {
        guard mode != .off else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    nonisolated static func identifier(_ id: UUID) -> String { "duo.reset." + id.uuidString }

    /// Removes an account's pending and already-delivered reset alerts (used when the account is removed).
    nonisolated static func cancel(_ id: UUID) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier(id)])
        center.removeDeliveredNotifications(withIdentifiers: [identifier(id)])
    }

    /// Drops reset alerts whose account no longer exists (e.g. removed while Duo wasn't running).
    nonisolated static func cancelOrphans(keeping keep: Set<String>) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let stale = requests.map(\.identifier).filter { $0.hasPrefix("duo.reset.") && !keep.contains($0) }
            if !stale.isEmpty { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: stale) }
        }
        center.getDeliveredNotifications { delivered in
            let stale = delivered.map(\.request.identifier).filter { $0.hasPrefix("duo.reset.") && !keep.contains($0) }
            if !stale.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }

    /// One pending alert per account, replaced on every refresh.
    static func schedule(profiles: [Profile], mode: ResetAlerts) {
        let center = UNUserNotificationCenter.current()
        let now = Date()
        cancelOrphans(keeping: Set(profiles.map { identifier($0.id) }))
        for profile in profiles {
            let id = identifier(profile.id)
            guard mode != .off, let usage = profile.usage, let reset = usage.fiveHourResets else {
                center.removePendingNotificationRequests(withIdentifiers: [id]); continue
            }
            // Within 30 s of the reset, leave any pending alert alone so it still fires.
            if reset <= now.addingTimeInterval(30) { continue }
            let used = usage.fiveHour ?? 0
            guard mode == .always ? used > 0 : used >= 70 else {
                center.removePendingNotificationRequests(withIdentifiers: [id]); continue
            }
            let content = UNMutableNotificationContent()
            content.title = "Claude is ready again"
            content.body = profiles.count > 1
                ? "\(profile.displayName): your 5-hour limit has reset. You can start working."
                : "Your 5-hour limit has reset. You can start working."
            content.sound = .default
            content.categoryIdentifier = category
            content.threadIdentifier = "duo.reset"
            content.userInfo = ["profile": profile.id.uuidString]
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: reset.timeIntervalSince(now) + 20, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }
}
