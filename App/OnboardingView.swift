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

            // The two cards as wide as their longest line in this language, and the buttons under them as wide as both.
            let nano = [String(localized: "Faster indexing", comment: "Welcome screen, the Nano model's card: what choosing it gives"),
                        String(localized: "Less memory", comment: "Welcome screen, the Nano model's card: what choosing it gives")]
            let small = [String(localized: "Better results", comment: "Welcome screen, the Small model's card: what choosing it gives"),
                         String(localized: "Slower indexing", comment: "Welcome screen, the Small model's card: what choosing it costs")]
            let cardWidth = ChoiceCard.width(titles: [ModelVariant.nano.title, ModelVariant.small.title], symbol: false,
                                             lines: nano + small, atLeast: (ModelDownloadButton.width - 12) / 2)
            HStack(alignment: .top, spacing: 12) {
                card(.nano, nano, cardWidth)
                card(.small, small, cardWidth)
            }
            .padding(.top, 4)
            .disabled(model.embeddingDownload.running)

            // No "choose a folder" escape hatch. Omni does not run arbitrary models: the load is
            // written for THIS architecture, and pointed at anything else it fails deep inside.
            // ModelLocator finds a Hugging Face snapshot or a staged copy on its own, and Settings >
            // Storage > Model keeps an explicit Change... for the rare case, where the surrounding
            // context makes it honest.
            VStack(spacing: 10) {
                ModelDownloadButton(title: String(localized: "Embedding Model", comment: "Welcome screen, beside the progress bar of the search model's download (a noun)"),
                                    label: String(localized: "Download Embedding Model", comment: "Welcome screen: the button that downloads the search model"), detail: "", bytes: size.downloadBytes,
                                    download: model.embeddingDownload, prominent: true, isDefault: true) { model.downloadModel(size) }
                ModelDownloadButton(title: String(localized: "OCR Model", comment: "Beside the progress bar of a download: the model that reads scanned pages (a noun)"),
                                    label: String(localized: "Download OCR Model", comment: "Button, on the welcome screen and in the empty OCR pane: downloads the model that reads scanned pages"),
                                    detail: String(localized: "Optional", comment: "Welcome screen: beside a model that need not be downloaded"), bytes: OCRModelCatalog.downloadBytes,
                                    download: model.ocrDownload, installed: !model.ocrInstalled.isEmpty) { model.downloadOCRModel() }
                if DecisionModelCatalog.runsHere {
                    ModelDownloadButton(title: String(localized: "Decision Model", comment: "Welcome screen, beside the progress bar of a download: the model that answers yes-or-no questions about a text (a noun)"),
                                        label: String(localized: "Download Decision Model", comment: "Welcome screen: the button that downloads the model that answers yes-or-no questions about a text"),
                                        detail: String(localized: "Optional", comment: "Welcome screen: beside a model that need not be downloaded"), bytes: DecisionModelCatalog.downloadBytes,
                                        download: model.decisionDownload, installed: model.decisionInstalled) { model.downloadDecisionModel() }
                }
            }
            .frame(width: 2 * cardWidth + 12)

            // A line here used to frame the macOS permission prompts before they fired:
            // "Next, Omni asks for access to Desktop, Documents, and Downloads." Nothing is
            // seeded on a first launch any more (AppModel.loadRoots), so no prompt follows the
            // download and there is nothing to frame - the user picks a folder when they are
            // ready and macOS asks then, in the context of their own choice.
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        // THE LANGUAGE, IN THE CORNER OF THE FIRST SCREEN (Han, 2026-12-30): whoever reads another language better
        // changes it before reading anything else. Not while a download runs: the change restarts Omni.
        .overlay(alignment: .topTrailing) {
            LanguageMenu()
                .disabled(model.embeddingDownload.running || model.ocrDownload.running || model.decisionDownload.running)
                .padding(14)
        }
        .task(id: size) { model.refreshEmbeddingBegun(size) }
        .task { model.refreshOCRInstalled() }
    }

    private func card(_ v: ModelVariant, _ lines: [String], _ width: CGFloat) -> some View {
        ChoiceCard(title: v.title, lines: lines, width: width, on: size == v) { size = v }
            .accessibilityIdentifier("onboarding.model.\(v.rawValue)")
    }
}

/// The welcome screen's language: a pop-up of the eight, each by its own name, the one Omni runs in chosen. Choosing
/// another keeps it and restarts Omni at once, since nothing is loaded yet and the next thing someone does here is read.
/// Settings > General has the same choice afterwards, with "System Default".
struct LanguageMenu: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "globe").foregroundStyle(.secondary).accessibilityHidden(true)
            Picker("Language", selection: Binding(get: { AppLanguage.running }, set: { AppLanguage.switchTo($0) })) {
                ForEach(AppLanguage.codes, id: \.self) { Text(verbatim: AppLanguage.name($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .accessibilityIdentifier("onboarding.language")
        }
        .font(.callout)
    }
}

