// MARB DEV menu-bar design system (Meterly / Glowly style), shared by the Claude Duo panel.
// Native SF Pro + SF Symbols, real Liquid Glass on macOS 26, a quiet material fallback before that.
import AppKit
import SwiftUI

// MARK: - Tokens

enum Duo {
    static let panelWidth: CGFloat = 340
    static let outer: CGFloat = 12
    static let gap: CGFloat = 10
    static let cardRadius: CGFloat = 16
    static let rowHeight: CGFloat = 32
    static let teal = Color(red: 0.08, green: 0.55, blue: 0.66)
    static let violet = Color(red: 0.55, green: 0.40, blue: 0.95)
    static let warning = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let critical = Color(red: 0.95, green: 0.30, blue: 0.28)

    /// Base colour below 70 %, orange from 70 %, red from 90 %.
    static func level(_ value: Double, base: Color) -> Color {
        value >= 90 ? critical : value >= 70 ? warning : base
    }
}

private struct GlassEnabledKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// Mirrors Settings → Glass appearance.
    var duoGlass: Bool {
        get { self[GlassEnabledKey.self] }
        set { self[GlassEnabledKey.self] = newValue }
    }
}

var duoHasLiquidGlass: Bool {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) { return true }
    #endif
    return false
}

// MARK: - Glass card

struct GlassCard: ViewModifier {
    var radius: CGFloat = Duo.cardRadius
    var tint: Color? = nil
    @Environment(\.duoGlass) private var glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        if glass && !reduceTransparency {
            live(content)
        } else {
            fallback(content)
        }
    }

    @ViewBuilder private func live(_ content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint.opacity(0.22)), in: .rect(cornerRadius: radius))
            } else {
                content.glassEffect(.regular, in: .rect(cornerRadius: radius))
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return content
            .background(shape.fill(tint.map { $0.opacity(0.13) } ?? Color.primary.opacity(0.05)))
            .overlay(shape.strokeBorder(tint.map { $0.opacity(0.45) } ?? Color.primary.opacity(0.08), lineWidth: 0.6))
    }
}

extension View {
    func glassCard(radius: CGFloat = Duo.cardRadius, tint: Color? = nil) -> some View {
        modifier(GlassCard(radius: radius, tint: tint))
    }
}

// MARK: - Buttons

/// Small capsule button: Liquid Glass on macOS 26, a soft pill before that.
struct CapsuleButton: View {
    let title: String
    var symbol: String? = nil
    var prominent = false
    var tint: Color = .accentColor
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    private var label: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .bold)) }
            Text(title).font(.system(size: 11.5, weight: .semibold))
        }
        .lineLimit(1)
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if prominent {
                Button(action: action) { label.padding(.horizontal, 2) }
                    .buttonStyle(.glassProminent).tint(tint).controlSize(.small)
            } else {
                Button(action: action) { label.foregroundStyle(.primary).padding(.horizontal, 2) }
                    .buttonStyle(.glass).controlSize(.small)
            }
        } else { legacy }
        #else
        legacy
        #endif
    }

    private var legacy: some View {
        Button(action: action) {
            label
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(Capsule().fill(prominent ? tint : Color.primary.opacity(0.07)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(prominent ? 0 : 0.08), lineWidth: 0.5))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// Icon-only circular button (gear, refresh, back).
struct CircleButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 28
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Button(action: action) {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: size - 10, height: size - 10)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.small)
            .help(help).accessibilityLabel(help)
        } else { legacy }
        #else
        legacy
        #endif
    }

    private var legacy: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.10 : 0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
        .onHover { hovering = $0 }
    }
}

// MARK: - Live dot

/// 6 pt status dot with a slow halo. The panel's only continuous animation.
struct LiveDot: View {
    var color: Color = .green
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            let eased = 1 - pow(1 - phase, 2)
            ZStack {
                Circle().fill(color.opacity(0.35 * (1 - eased))).frame(width: 6 + 8 * eased, height: 6 + 8 * eased)
                Circle().fill(color).frame(width: 6, height: 6)
            }
            .frame(width: 14, height: 14)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Native pop-up menu

/// Real NSMenu at the pointer, with checkmarks and section headers. Never a fake dropdown.
@MainActor enum PopMenu {
    struct Item {
        var title = ""
        var checked = false
        var enabled = true
        var kind = Kind.action
        var action: () -> Void = {}
        enum Kind { case action, separator, header }
        static var separator: Item { Item(kind: .separator) }
        static func header(_ title: String) -> Item { Item(title: title, kind: .header) }
        static func choice(_ title: String, checked: Bool = false, enabled: Bool = true, _ action: @escaping () -> Void) -> Item {
            Item(title: title, checked: checked, enabled: enabled, action: action)
        }
    }

    private final class Target: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    static func show(_ items: [Item]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            switch item.kind {
            case .separator: menu.addItem(.separator())
            case .header:
                if #available(macOS 14.0, *) { menu.addItem(.sectionHeader(title: item.title)) }
                else { let header = NSMenuItem(title: item.title, action: nil, keyEquivalent: ""); header.isEnabled = false; menu.addItem(header) }
            case .action:
                let target = Target(item.action)
                let entry = NSMenuItem(title: item.title, action: #selector(Target.fire), keyEquivalent: "")
                entry.target = target
                entry.representedObject = target // NSMenuItem holds its target weakly.
                entry.state = item.checked ? .on : .off
                entry.isEnabled = item.enabled
                menu.addItem(entry)
            }
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

// MARK: - Settings rows

struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .bold)).tracking(0.6).foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(spacing: 0) { content }.glassCard()
        }
    }
}

struct RowDivider: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            .padding(.leading, 40).padding(.trailing, 11)
    }
}

private struct RowShell<Trailing: View>: View {
    let icon: String
    let title: String
    @ViewBuilder let trailing: Trailing
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 20)
            Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            trailing
        }
        .padding(.horizontal, 11)
        .frame(height: Duo.rowHeight)
        .contentShape(Rectangle())
    }
}

struct ToggleRow: View {
    let icon: String
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        RowShell(icon: icon, title: title) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.mini).labelsHidden()
        }
        .accessibilityElement(children: .combine)
    }
}

/// A row whose value opens a real NSMenu. Hover highlight only here.
struct MenuRow: View {
    let icon: String
    let title: String
    let value: String
    let items: () -> [PopMenu.Item]
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button { PopMenu.show(items()) } label: {
            RowShell(icon: icon, title: title) {
                HStack(spacing: 5) {
                    Text(value).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.tertiary)
                }
            }
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(hovering && enabled ? 0.07 : 0)).padding(.horizontal, 3))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(title), \(value)")
    }
}

struct ButtonRow: View {
    let icon: String
    let title: String
    let button: String
    let action: () -> Void
    var body: some View {
        RowShell(icon: icon, title: title) {
            CapsuleButton(title: button, action: action)
        }
    }
}

/// A plain tappable row (About, etc.).
struct LinkRow: View {
    let icon: String
    let title: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            RowShell(icon: icon, title: title) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
            }
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.07 : 0)).padding(.horizontal, 3))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Measured scroll

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Sizes to its content and scrolls only when the content is taller than `maxHeight`.
struct MeasuredScroll<Content: View>: View {
    let maxHeight: CGFloat
    var measure = true
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        if !measure {
            content
        } else if height > 0 && height <= maxHeight {
            // Fits: no ScrollView, so glass cards aren't clipped into a grey rectangle at the edges.
            measured
        } else {
            ScrollView(.vertical) { measured.padding(.vertical, 2) }
                .scrollIndicators(.automatic)
                .frame(height: height > 0 ? maxHeight : 1)
        }
    }

    private var measured: some View {
        content
            .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
            .onPreferenceChange(HeightKey.self) { if abs(height - $0) > 0.5 { height = $0 } }
    }
}
