import SwiftUI
import AppKit

/// About Omni: the standard About panel's content (icon, name, version, link, copyright) in a
/// window of Omni's own, because here the logo is a control and the system's panel takes none.
/// Five clicks on it in a row turn developer mode on or off (Han, 2026-12-02), which the version's line
/// says; what the mode shows is in `AppModel.developerMode`. And the mole digs (MoleDig).
struct AboutView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The logo's side and the space above it, which the perf script's `logoclick` aims by.
    static let logoSide: CGFloat = 64
    static let topPadding: CGFloat = 4
    static let width: CGFloat = 284
    static let sponsor = URL(string: "https://github.com/sponsors/hanxiao")!

    @State private var dig = MoleDig()
    /// Clicks of the row under way, and how many there have been: what the hop and the ring start by.
    @State private var row = 1
    @State private var clicks = 0
    private var hole: CGPoint { CGPoint(x: Self.width / 2, y: Self.topPadding + Self.logoSide * 0.62) }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    private static let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? ""

    var body: some View {
        VStack(spacing: 0) {
            // A plain button, not a tap gesture: the press dims it as any clicked image does, and
            // VoiceOver and Full Keyboard Access reach it. The mole without its tile, which is
            // lighter at this size than the full app icon.
            Button { clicked() } label: {
                Image("Mole")
                    .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: Self.logoSide, height: Self.logoSide)
                    .hop(row, trigger: clicks)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "Omni"))
            .accessibilityIdentifier("about.logo")

            AboutLink(url: Self.sponsor) { HStack(spacing: 4) { Image(systemName: "cup.and.saucer.fill"); Text("Sponsor") } }
                .padding(.top, 6)
                .accessibilityIdentifier("about.sponsor")

            Text(verbatim: "Omni").font(.headline).padding(.top, 12)
            Text(model.developerMode
                 ? String(localized: "Version \(Self.version), developer mode", comment: "About Omni, under the app's name, with developer mode on. %@ is the version (\"0.25.4\")")
                 : String(localized: "Version \(Self.version)", comment: "About Omni, under the app's name. %@ is the version (\"0.25.4\")"))
                .font(.subheadline).padding(.top, 2)
                .accessibilityIdentifier("about.version")
            AboutLink(url: URL(string: "https://hanxiao.io/omni/")!) { Text(verbatim: "hanxiao.io/omni") }
                .padding(.top, 12)
            if !Self.copyright.isEmpty {
                Text(Self.copyright).font(.caption).foregroundStyle(.secondary).padding(.top, 12)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24).padding(.top, Self.topPadding).padding(.bottom, 20)
        .frame(width: Self.width)
        .ripple(row, from: hole, trigger: clicks)
        // Behind the words and the mole, and up into the title bar.
        .background { GeometryReader { g in
            MoleDigView(dig: dig, hole: CGPoint(x: hole.x, y: hole.y + g.safeAreaInsets.top)).ignoresSafeArea()
        } }
    }

    private func clicked() {
        let n = model.logoClicked()
        guard !reduceMotion else { return }
        row = n; clicks += 1
        dig.click(n)
        let last = clicks
        Task {
            try? await Task.sleep(for: .seconds(MoleDig.life + 1.5))
            if last == clicks { dig.clear() }
        }
    }
}

/// A link drawn by SwiftUI: `Link` is an AppKit view, which a shader (`ripple`) draws a placeholder for.
private struct AboutLink<Title: View>: View {
    @Environment(\.openURL) private var openURL
    let url: URL
    @ViewBuilder let title: Title

    var body: some View {
        if #available(macOS 15.0, *) { button.pointerStyle(.link) } else { button }
    }

    private var button: some View {
        Button { openURL(url) } label: { title.contentShape(Rectangle()) }
            .buttonStyle(.plain).font(.subheadline).foregroundStyle(Color(nsColor: .linkColor))
            .accessibilityAddTraits(.isLink)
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
        win.title = String(localized: "About Omni", comment: "Title of the About window: not drawn, read by VoiceOver")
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
