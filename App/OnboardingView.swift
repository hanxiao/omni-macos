import SwiftUI
import AppKit
import OmniKit

struct OnboardingView: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var size: ModelVariant = .nano

    // House rules for this screen, so it stays calm as copy changes:
    // - TWO type sizes: `.title` for the one headline, `.callout` for every other string.
    // - TWO text colors: primary for what you act on, secondary for everything that explains it.
    //   No tertiary/quaternary text - stacking greys is what made this read as a wall.
    // - ONE thing to decide, the embedding model's size, with Nano chosen: Return downloads it. The
    //   cards are the ones the next screen asks its question with (ComputeChoiceView).
    // - The OCR and decision models are add-ons, under it, and say they are optional.
    var body: some View {
        VStack(spacing: 18) {
            // The plain mole, through the same view as every status screen: one size, one colour.
            StatusGlyph(symbol: CenteredStatus.mole)
            Text("Welcome to Omni")
                .font(.title).fontWeight(.semibold)
            // Names what downloads, so a second download right after install is not read as a mistake.
            Text("Omni needs its search model before it can start.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 440)

            HStack(alignment: .top, spacing: 12) {
                card(.nano, ["Faster indexing", "Less memory"])
                card(.small, ["Better results", "Slower indexing"])
            }
            .padding(.top, 4)
            .disabled(model.embeddingDownload.running)

            // No "choose a folder" escape hatch. Omni does not run arbitrary models: the load is
            // written for THIS architecture, and pointed at anything else it fails deep inside.
            // ModelLocator finds a Hugging Face snapshot or a staged copy on its own, and Settings >
            // Storage > Model keeps an explicit Change... for the rare case, where the surrounding
            // context makes it honest.
            VStack(spacing: 10) {
                ModelDownloadButton(title: "Embedding Model", detail: "", bytes: size.downloadBytes,
                                    download: model.embeddingDownload, prominent: true, isDefault: true) { model.downloadModel(size) }
                ModelDownloadButton(title: "OCR Model", detail: "Optional", bytes: OCRModelCatalog.downloadBytes,
                                    download: model.ocrDownload, installed: !model.ocrInstalled.isEmpty) { model.downloadOCRModel() }
                if DecisionModelCatalog.runsHere {
                    ModelDownloadButton(title: "Decision Model", detail: "Optional", bytes: DecisionModelCatalog.downloadBytes,
                                        download: model.decisionDownload, installed: model.decisionInstalled) { model.downloadDecisionModel() }
                }
            }
            .frame(width: ModelDownloadButton.width)

            // A line here used to frame the macOS permission prompts before they fired:
            // "Next, Omni asks for access to Desktop, Documents, and Downloads." Nothing is
            // seeded on a first launch any more (AppModel.loadRoots), so no prompt follows the
            // download and there is nothing to frame - the user picks a folder when they are
            // ready and macOS asks then, in the context of their own choice.
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        .task(id: size) { model.refreshEmbeddingBegun(size) }
        .task { model.refreshOCRInstalled() }
    }

    private func card(_ v: ModelVariant, _ lines: [String]) -> some View {
        ChoiceCard(title: v.title, lines: lines, width: (ModelDownloadButton.width - 12) / 2, on: size == v) { size = v }
            .accessibilityIdentifier("onboarding.model.\(v.rawValue)")
    }
}
