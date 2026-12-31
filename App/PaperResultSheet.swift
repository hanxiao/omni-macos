import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OmniKit

/// The benchmark's final dialog: the table, the machine it ran on, and what about the run makes it
/// suspect. The full report - every metric with its runs - is one toggle away, and Copy and Save
/// take that text, character for character.
struct PaperResultSheet: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var showReport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let report = model.lastPaperReport {
                header(report)
                let warnings = Self.warnings(report.result)
                if !warnings.isEmpty { warningStrip(warnings) }
                if showReport { reportBox(model.lastPaperReportText) } else { tableBox(report.table) }
                footer(report)
            } else {
                // Only reachable if the report was cleared underneath the sheet. Say so rather than
                // showing an empty box that looks like a run which measured nothing.
                Text("No benchmark report").font(.headline)
                Spacer()
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .onExitCommand { dismiss() }   // Esc closes, matching the native sheet expectation
    }

    // MARK: - Pieces

    @ViewBuilder private func header(_ report: PaperReport) -> some View {
        Text(report.result.status == .complete ? "Benchmark" : "Benchmark \u{00B7} \(report.result.casesOK) of \(report.result.casesTotal) tests").font(.headline)
        Text(Self.subtitle(report))
            .font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Capped at six lines: a run where every case skipped would otherwise push the report itself
    /// off the sheet, and the full list is in the export's own warning block either way.
    @ViewBuilder private func warningStrip(_ warnings: [String]) -> some View {
        let shown = warnings.prefix(6)
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(shown), id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .labelStyle(.titleAndIcon)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if warnings.count > shown.count {
                Text("+\(warnings.count - shown.count) more")
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.orange)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// The table, one group per section: a latency row shows its percentiles and worst sample, a
    /// rate or a share its one value.
    @ViewBuilder private func tableBox(_ rows: [BenchRow]) -> some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(BenchTable.groups, id: \.self) { group in
                    let g = rows.filter { $0.group == group }
                    if !g.isEmpty {
                        GridRow {
                            Text(group).font(.subheadline.weight(.semibold))
                            ForEach(BenchTable.latencyColumns, id: \.self) { c in
                                Text(c).font(.caption).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            }
                            Text("").gridCellUnsizedAxes(.horizontal)
                        }
                        .padding(.top, 6)
                        ForEach(g) { r in
                            GridRow {
                                // The value cells take all the width they are offered, and the label,
                                // which can wrap, was left its least: half the rows on two lines beside
                                // an empty table. A floor one line of most labels fits in.
                                Text(r.task).font(.callout).frame(minWidth: 240, alignment: .leading)
                                if let v = r.cells["value"] {
                                    Text(Self.number(v) + " " + r.unit).font(.callout.monospacedDigit())
                                        .gridCellColumns(4).gridColumnAlignment(.trailing)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                } else {
                                    ForEach(BenchTable.latencyColumns, id: \.self) { c in
                                        Text(r.cells[c].map(Self.number) ?? "\u{2013}").font(.callout.monospacedDigit())
                                    }
                                }
                                Text(r.cells["value"] != nil ? "" : (r.cells["op"].map { String(format: "ms  (write %.1f s)", $0) } ?? "ms"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
    }

    private static func number(_ v: Double) -> String {
        v >= 1000 ? String(format: "%.0f", v) : v >= 100 ? String(format: "%.1f", v) : String(format: "%.2f", v)
    }

    private func reportBox(_ text: String) -> some View {
        // A list of samples runs to thousands of characters: its beginning here, all of it in Copy, Save and the file.
        let shown = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.utf8.count > 240 ? $0.prefix(200) + "\u{2026}" : $0 }.joined(separator: "\n")
        return ScrollView {
            Text(shown)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
    }

    @ViewBuilder private func footer(_ report: PaperReport) -> some View {
        HStack {
            Button(copied ? "Copied" : "Copy") {
                OmniPasteboard.copy(model.lastPaperReportText)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            }
            Button("Save\u{2026}") {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = report.suggestedFileName
                panel.allowedContentTypes = [.plainText]
                if panel.runModal() == .OK, let url = panel.url {
                    try? model.lastPaperReportText.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            Toggle("Full Report", isOn: $showReport).toggleStyle(.button)
            Spacer()
            delivery(report)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        // The auto-saved copy, written before this dialog appeared. Stated so that Done, a crash or
        // a closed laptop is never what loses a long run.
        if let url = model.lastPaperReportURL {
            Text(url.path)
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle)
        } else {
            Text("Not auto-saved")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    /// Whether this report has gone to the collector, or the button that sends it.
    @ViewBuilder private func delivery(_ report: PaperReport) -> some View {
        switch ProfilingService.shared.delivery(report.result.runId) {
        case .notSent:
            Button("Send") { model.sendBenchmarkReport() }
                .help("Send this report to hanxiao.io/omni: chip, memory, macOS version, running conditions and timings")
        case .waiting: Text("Not sent yet").foregroundStyle(.secondary).help("Sent as soon as there is a connection")
        case .sent: Text("Sent").foregroundStyle(.secondary)
        case .refused(let why): Text("Not accepted").foregroundStyle(.secondary).help(why)
        }
    }

    // MARK: - Lines

    /// "Apple M2 (4P+4E) · 8 GB · CAP-3 · nano · suite paper-v1 · 9m 12s · 11 of 11 cases ok"
    private static func subtitle(_ report: PaperReport) -> String {
        let s = report.statics
        let cores = s.cpuECores > 0 ? " (\(s.cpuPCores)P+\(s.cpuECores)E)" : ""
        let memory = String(format: "%.0f GB", Double(s.memoryBytes) / 1_073_741_824)
        let r = report.result
        return [s.chip + cores, memory, r.capClass.rawValue, report.app.modelVariant,
                String(localized: "suite \(r.suite)", comment: "Benchmark results sheet (developer mode), in the line under the title. %@ is the test suite's name (\"bench-v12\")"),
                duration(r.wallSeconds),
                String(localized: "\(r.casesOK) of \(r.casesTotal) cases ok", comment: "Benchmark results sheet (developer mode), in the line under the title: test cases that ran well, of all cases")]
            .joined(separator: "  \u{00B7}  ")
    }

    /// What makes this run suspect. Derived from the result, never from the rendered text: the
    /// export carries the same warnings, and both must come from the same numbers.
    static func warnings(_ r: PaperSuiteResult) -> [String] {
        var w: [String] = []
        if r.status != .complete {
            w.append("\(r.casesTotal - r.casesOK) of \(r.casesTotal) tests did not finish.")
        }
        if r.scale < 1.0 {
            w.append(String(format: "Smoke run at scale %.3f: every row covers less work than a full run.", r.scale))
        }
        for c in r.cases where c.status != .ok {
            w.append("\(c.id) \(c.status.rawValue)" + (c.note.map { ": " + $0 } ?? ""))
        }
        return w
    }

    private static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}
