import SwiftUI
import OmniKit

/// Neural Engine or GPU, all or nothing: on the Neural Engine every model Omni runs for search and
/// indexing (text, images, video, audio, tags) stays off the GPU; on the GPU it is fastest and shares
/// the GPU with other apps (index.md, "The Neural Engine, all or nothing": beside another app's GPU
/// work that app lost 0.7% with Omni on the Neural Engine and 31% with it on the GPU). The UI names
/// it "Neural Engine (ANE)" everywhere (Han, 2026-10-23).
enum ComputeUnitFacts {
    static func name(_ u: OmniEngine.ComputeUnit) -> String {
        u == .neuralEngine
            ? String(localized: "Neural Engine (ANE)", comment: "Title of a card on the first-run screen \"Where Omni runs\": Apple's name for the chip's neural processor, with its abbreviation. Written as Apple writes it in this language; \"(ANE)\" stays")
            : "GPU"
    }
    static func symbol(_ u: OmniEngine.ComputeUnit) -> String { u == .neuralEngine ? "brain" : "cpu" }

    /// Under the one-time build's bar: what it does now, and the time left once there is a rate.
    static func buildLine(_ b: OmniEngine.NeuralEngineBuild) -> String {
        let doing: String
        switch b.stage {
        case .writing: doing = String(localized: "Writing the model", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": step of the one-time build, the model's file is being written")
        case .text: doing = String(localized: "Compiling the text model", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": step of the one-time build")
        case .longText: doing = String(localized: "Compiling for long videos", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": step of the one-time build, the programs that long videos need")
        case .images: doing = String(localized: "Compiling the image model", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": step of the one-time build")
        case .audio: doing = String(localized: "Compiling the audio model", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": step of the one-time build")
        case .loading: doing = String(localized: "Loading", comment: "Settings > Models, under \"Use the Neural Engine (ANE)\": the compiled programs are being loaded (a status, not a button)")
        }
        guard let s = b.secondsLeft, b.stage != .loading else { return doing }
        let left = TimeLeft.left(s)   // the same words as Storage's estimate
        return left.isEmpty ? doing : String(localized: "\(doing) · \(left)", comment: "Settings > Models, the Neural Engine build's line: the step, then the time left, each translated by itself (\"Compiling the text model · about 2 min left\")")
    }
}

/// The screen after the first download: where the model runs. One decision, the GPU chosen and on
/// the left (what Omni has always done: Han, 2026-10-23), Continue. The OnboardingView house rules:
/// `.title` once, `.callout` for the rest, primary for what you act on and secondary for what
/// explains it.
struct ComputeChoiceView: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var choice: OmniEngine.ComputeUnit = .gpu

    var body: some View {
        VStack(spacing: 18) {
            StatusGlyph(symbol: CenteredStatus.mole)
            Text("Where Omni runs")
                .font(.title).fontWeight(.semibold)
            let gpu = [String(localized: "Fastest", comment: "First-run screen \"Where Omni runs\", a line on the GPU card: the fastest choice"),
                       String(localized: "Shares the GPU with other apps", comment: "First-run screen \"Where Omni runs\", a line on the GPU card"),
                       String(localized: "Higher power", comment: "First-run screen \"Where Omni runs\", a line on the GPU card: uses more electric power")]
            let engine = [String(localized: "Never uses the GPU", comment: "First-run screen \"Where Omni runs\", a line on the Neural Engine card"),
                          String(localized: "Low power", comment: "First-run screen \"Where Omni runs\", a line on the Neural Engine card: uses little electric power"),
                          String(localized: "Slower indexing", comment: "First-run screen \"Where Omni runs\", a line on the Neural Engine card")]
            let width = ChoiceCard.width(titles: [ComputeUnitFacts.name(.gpu), ComputeUnitFacts.name(.neuralEngine)], symbol: true,
                                         lines: gpu + engine, atLeast: 210)
            HStack(alignment: .top, spacing: 12) {
                card(.gpu, gpu, width)
                card(.neuralEngine, engine, width)
            }
            .padding(.top, 4)
            Text("Change it in Settings > Models.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Continue") { model.finishComputeChoice(choice) }
                .accessibilityIdentifier("compute.continue")
                .controlSize(.large).buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .focusEffectDisabled()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func card(_ unit: OmniEngine.ComputeUnit, _ lines: [String], _ width: CGFloat) -> some View {
        ChoiceCard(title: ComputeUnitFacts.name(unit), symbol: ComputeUnitFacts.symbol(unit), lines: lines, width: width,
                   on: choice == unit) { choice = unit }
            .accessibilityIdentifier("compute.card.\(unit.rawValue)")
    }
}

/// One of a few things to choose between on a first-run screen: what it is and what comes with it.
struct ChoiceCard: View {
    let title: String
    var symbol: String?
    let lines: [String]
    var width: CGFloat = 210
    let on: Bool
    let choose: () -> Void

    /// The width at which no card of a row wraps a line, and `atLeast` where that is enough (English, as it was drawn
    /// before the app had other languages). The French for "Faster indexing" is 9 points wider than half the welcome
    /// screen's column and took two lines, on one card of two. Measured as the card draws: callout, the title medium
    /// beside its mark (and its symbol), 12 points round.
    static func width(titles: [String], symbol: Bool, lines: [String], atLeast: CGFloat) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let medium = NSFont.systemFont(ofSize: font.pointSize, weight: .medium)
        func wide(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        let head = (titles.map { wide($0, medium) }.max() ?? 0) + 8 + 18 + (symbol ? 26 : 0)
        let body = lines.map { wide($0, font) }.max() ?? 0
        return max(atLeast, max(head, body) + 24 + 2)
    }

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let symbol { Image(systemName: symbol) }
                    Text(title).fontWeight(.medium)
                    Spacer(minLength: 8)
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(on ? Color.accentColor : .secondary)
                }
                ForEach(lines, id: \.self) { Text($0).foregroundStyle(.secondary) }
            }
            .font(.callout)
            .padding(12)
            .frame(width: width, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// One Neural Engine build's cancel flag, read on the build's thread between compiles and set on the
/// main actor when the setting changes (AppModel.applyComputeUnit).
final class AneBuildGate: @unchecked Sendable {
    let generation: Int
    private let lock = NSLock()
    private var _cancelled = false
    init(_ generation: Int) { self.generation = generation }
    var cancelled: Bool {
        get { lock.withLock { _cancelled } }
        set { lock.withLock { _cancelled = newValue } }
    }
}
