import SwiftUI
import AppKit

/// About Omni: the standard About panel's content (icon, name, version, link, copyright) in a
/// window of Omni's own, because here the logo is a control and the system's panel takes none.
/// Five clicks on it in a row turn developer mode on or off (Han, 2026-12-02); the line under the
/// icon is that state and nothing else. What the mode shows is in `AppModel.developerMode`.
struct AboutView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The logo's side and the space above it, which the perf script's `logoclick` aims by.
    static let logoSide: CGFloat = 64
    static let topPadding: CGFloat = 4

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    private static let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? ""

    var body: some View {
        VStack(spacing: 0) {
            // A plain button, not a tap gesture: the press dims it as any clicked image does, and
            // VoiceOver and Full Keyboard Access reach it. The mole without its tile, which is
            // lighter at this size than the full app icon.
            Button { model.logoClicked() } label: {
                Image("Mole")
                    .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: Self.logoSide, height: Self.logoSide)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Omni")
            .accessibilityIdentifier("about.logo")

            // Always laid out, so the window does not change size under the pointer on the fifth
            // click; drawn only in the mode.
            Text("Developer mode on")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.top, 4)
                .opacity(model.developerMode ? 1 : 0)
                .accessibilityHidden(!model.developerMode)
                .accessibilityIdentifier("about.developerMode")

            Text("Omni").font(.headline).padding(.top, 6)
            Text("Version \(Self.version)").font(.subheadline).padding(.top, 2)
            Link("hanxiao.io/omni", destination: URL(string: "https://hanxiao.io/omni/")!)
                .font(.subheadline).padding(.top, 12)
            if !Self.copyright.isEmpty {
                Text(Self.copyright).font(.caption).foregroundStyle(.secondary).padding(.top, 12)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24).padding(.top, Self.topPadding).padding(.bottom, 20)
        .frame(width: 284)
        .animation(reduceMotion ? nil : .snappy, value: model.developerMode)
    }
}

/// The one About window, kept once made so reopening is instant (as the Shortcuts window is).
@MainActor
enum AboutWindow {
    private(set) static var window: NSWindow?

    static func show(_ model: AppModel) {
        if let w = window {
            w.makeKeyAndOrderFront(nil); NSApp.activate(); return
        }
        // A PANEL, as the system's About is: it takes the keyboard and never becomes the main
        // window. As a window it did, and a sheet meant for the main window (the update offer and
        // its release notes, Updater.present) would have hung from these 284 points.
        let win = NSPanel(contentViewController: NSHostingController(rootView: AboutView().environment(model)))
        // The system panel's chrome: a bare title bar over the content, close alone enabled.
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.hidesOnDeactivate = false   // a panel's default; the system's About stays up
        win.title = "About Omni"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isExcludedFromWindowsMenu = true
        win.isReleasedWhenClosed = false
        win.identifier = NSUserInterfaceItemIdentifier("about")
        win.center()
        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
