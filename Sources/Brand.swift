import AppKit
import SwiftUI

enum Brand {
    static let name = "Claude Duo"
    static let developer = "Marb Dev"
    static let website = URL(string: "https://marb.dev/")!
    static let bundleID = "dev.marb.claudeduo"
    static let version = "0.5.4"
    static let build = "11"
}

struct DuoMark: View {
    var size: CGFloat = 34
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.3)
                .fill(LinearGradient(colors: [Color(red: 0.07, green: 0.55, blue: 0.62), Color(red: 0.12, green: 0.34, blue: 0.66)], startPoint: .topLeading, endPoint: .bottomTrailing))
            HStack(spacing: -size * 0.15) {
                Circle().stroke(.white.opacity(0.95), lineWidth: size * 0.075)
                Circle().stroke(.white.opacity(0.65), lineWidth: size * 0.075)
            }.frame(width: size * 0.67, height: size * 0.42)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

@MainActor enum AboutDuo {
    static var window: NSWindow?
    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "About Claude Duo"; panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView:
            VStack(spacing: 12) {
                DuoMark(size: 64)
                Text(Brand.name).font(.title.bold())
                Text("Version \(Brand.version) · Developed and maintained by \(Brand.developer)").font(.caption).foregroundStyle(.secondary)
                Link("marb.dev", destination: Brand.website)
                Divider()
                Text("© 2026 \(Brand.developer). Released under the MIT License.")
                    .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("Independent software. Not affiliated with or endorsed by Anthropic.")
                    .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("View License") {
                    if let url = Bundle.main.url(forResource: "LICENSE", withExtension: nil) { NSWorkspace.shared.open(url) }
                }
            }.padding(22).frame(width: 400, height: 320))
        panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); window = panel
    }
}
