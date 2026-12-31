import Network
import OmniLink
import SwiftUI

/// Linking Macs (docs/notes/link.md, "Pairing"), laid out like Finder's Connect to Server: a list, an address field,
/// Cancel and a default button. Open on BOTH Macs it is the Link window: this Mac is visible and accepts a request.
/// It also comes up by itself for Macs that a linked Mac can connect this one with, all of them at once.
///
/// The Mac that starts shows six digits; the other asks for them. One Mac has the sheet to itself; of several, each
/// is a row with its own digits, and they are linked in any order.
struct LinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    /// Rows whose checkbox is not as it begins: on for the Macs it came up about, off in the Link window.
    @State private var flipped: Set<String> = []
    @State private var typed: [String: String] = [:]
    @State private var typedError: [String: String] = [:]
    @State private var withoutCodes = false
    @FocusState private var focused: String?
    @State private var hugIn = false

    private var link: LinkController { model.link }

    var body: some View {
        let open = link.listed, running = link.pairings
        VStack(alignment: .leading, spacing: 14) {
            if running.count == 1, open.isEmpty || !link.aboutOffers {
                single(running[0])
            } else if link.aboutOffers, running.isEmpty, open.count == 1 {
                offered(open[0])
            } else if link.aboutOffers, running.isEmpty, open.isEmpty {
                // That is over: declined, cancelled, or no longer there to link with.
                Color.clear.frame(height: 1).onAppear { dismiss() }
            } else {
                list(open, running)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { withoutCodes = link.linksOffered; link.setWindowOpen(true) }
        .onDisappear { link.setWindowOpen(false) }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) { Spacer(); content() }.padding(.top, 4)
    }

    // MARK: - Several

    private func ticked(_ id: String) -> Bool { flipped.contains(id) != link.aboutOffers }

    @ViewBuilder private func list(_ open: [LinkController.Candidate], _ running: [LinkController.Pairing]) -> some View {
        @Bindable var link = model.link
        let picked = open.map(\.id).filter(ticked), over = running.allSatisfy(\.isOver), rows = open.count + running.count
        Text(!link.aboutOffers ? "Link a Mac" : running.isEmpty ? "Link with these Macs?" : "Link Macs").font(.headline)
        if link.aboutOffers, running.isEmpty {
            Text("Your linked Macs can connect this one with them. You can also do this later in Settings.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        List {
            ForEach(running) { p in LinkSheetRow(name: p.name, model: p.model, caption: caption(p)) { trailing(p) } }
            ForEach(open) { c in
                LinkSheetRow(name: c.name, model: c.model, caption: nil,
                             ticked: Binding(get: { ticked(c.id) }, set: { if $0 == ticked(c.id) { return }; flipped.formSymmetricDifference([c.id]); address = "" })) {
                    Text(LinkedMacIcon.way(link, c.way)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .modifier(LinkListFrame(empty: rows == 0))
        .frame(height: min(CGFloat(max(rows, 3)), 6) * LinkRowMetrics.height + 12)
        .overlay { if rows == 0 { nobody } }
        if !link.aboutOffers {
            TextField("Name or address", text: $address)
                .textFieldStyle(.roundedBorder)
                .onSubmit { start(picked) }
                .onAppear { link.openToOthers() }
        }
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Allow linked Macs to search this Mac", isOn: $link.alsoShare)
            if open.contains(where: { if case .through = $0.way { true } else { false } }) {
                Toggle("Link relayed Macs without a code", isOn: $withoutCodes)
                    .help("Where the other Mac is set to this too")
            }
        }
        HStack(spacing: 8) {
            if !link.aboutOffers {
                Text(link.port.map { String(localized: "\(link.name) \u{00B7} port \(String($0))", comment: "Link a Mac sheet, bottom left: this Mac's name and the port it listens on. First placeholder: this Mac's name. Second: the port number") } ?? link.name)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if !running.isEmpty, over, picked.isEmpty, address.isEmpty {
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button(link.aboutOffers && running.isEmpty ? "Not Now" : "Cancel") {
                    if link.aboutOffers, running.isEmpty { link.decline(open.map(\.id)) }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if !open.isEmpty || !link.aboutOffers {
                    Button(picked.count > 1 ? "Link \(picked.count) Macs" : "Link") { start(picked) }.keyboardShortcut(.defaultAction)
                        .disabled(picked.isEmpty && address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(.top, 4)
    }

    private func start(_ picked: [String]) {
        // What it asked about and was left off is not asked about again.
        if link.aboutOffers { link.decline(link.listed.map(\.id).filter { !picked.contains($0) }) }
        if link.linksOffered != withoutCodes { link.linksOffered = withoutCodes }
        let a = address.trimmingCharacters(in: .whitespaces)
        link.link(picked)
        if !a.isEmpty { link.link(address: a); address = "" }
    }

    /// Nobody to list.
    @ViewBuilder private var nobody: some View {
        VStack(spacing: 8) {
            if let issue = link.discoveryIssue {
                Text(EngineText.shown(issue)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                ProgressView().controlSize(.small)
                Text("Open Link a Mac on the other Mac").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
    }

    private func caption(_ p: LinkController.Pairing) -> (String, Bool)? {
        switch p.state {
        case .connecting: (String(localized: "Connecting\u{2026}", comment: "Link a Mac sheet, under a Mac's name in the list: this Mac is reaching it"), false)
        case .code: (String(localized: "Enter this code on that Mac", comment: "Link a Mac sheet, under a Mac's name in the list, beside six digits this Mac shows"), false)
        case .typing: typedError[p.id].map { ($0, true) } ?? (String(localized: "Enter the code it shows", comment: "Link a Mac sheet, under a Mac's name in the list, beside a field for the six digits that Mac shows"), false)
        case .linked: (String(localized: "Linked", comment: "Link a Mac sheet, under a Mac's name in the list: the two Macs are now linked (a state, not a button)"), false)
        case .failed(let why): (why, true)
        }
    }

    @ViewBuilder private func trailing(_ p: LinkController.Pairing) -> some View {
        switch p.state {
        case .connecting:
            ProgressView().controlSize(.small)
        case .code(let c):
            Text(LinkPairing.display(c)).font(.title3.weight(.semibold).monospacedDigit()).textSelection(.enabled)
        case .typing:
            TextField("000 000", text: digits(p.id))
                .textFieldStyle(.roundedBorder).font(.body.monospacedDigit()).multilineTextAlignment(.center)
                .frame(width: 88)
                .focused($focused, equals: p.id)
                .onAppear { if focused == nil { focused = p.id } }
                .accessibilityLabel("Code shown on \(p.name)")
        case .linked:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            if !p.came { Button("Try Again") { link.tryAgain(p.id) }.controlSize(.small) }
        }
    }

    /// Digits only, six at most, and sent with the sixth.
    private func digits(_ id: String) -> Binding<String> {
        Binding(get: { typed[id] ?? "" }, set: { t in
            let d = String(LinkPairing.normalize(t).prefix(6))
            typed[id] = d
            if d.count == 6 { submit(id) }
        })
    }

    private func submit(_ id: String) {
        typedError[id] = link.submit(typed[id] ?? "", for: id)
        typed[id] = ""
    }

    // MARK: - One

    /// One that a linked Mac can connect this one with. Shown by itself, once.
    @ViewBuilder private func offered(_ mac: LinkController.Candidate) -> some View {
        HStack(spacing: 14) {
            Image(nsImage: MacPicture.of(mac.model)).resizable().interpolation(.high).frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text("Link with \(mac.name)?").font(.headline)
                Text("\(between(mac)) can connect the two. You can also do this later in Settings.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        buttons {
            Button("Not Now") { link.decline([mac.id]); dismiss() }.keyboardShortcut(.cancelAction)
            Button("Link") { link.link([mac.id]) }.keyboardShortcut(.defaultAction)
        }
    }

    private func between(_ mac: LinkController.Candidate) -> String {
        if case .through(let v) = mac.way { link.name(of: v) } else { "Omni" }
    }

    @ViewBuilder private func single(_ p: LinkController.Pairing) -> some View {
        switch p.state {
        case .connecting:
            Text("Link a Mac").font(.headline)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting to \(p.name)\u{2026}").foregroundStyle(.secondary)
            }
            buttons { Button("Cancel") { link.clearPairings() }.keyboardShortcut(.cancelAction) }
        case .code(let code):
            Text("Enter this code on \(p.name)").font(.headline)
            CodeBoxes(digits: code)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(LinkPairing.display(code))
                .accessibilityIdentifier("link.shownCode")
            buttons { Button("Cancel") { link.clearPairings() }.keyboardShortcut(.cancelAction) }
        case .typing:
            typing(p)
        case .linked:
            linked(p)
        case .failed(let why):
            Text("Couldn\u{2019}t link with \(p.name)").font(.headline)
            Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            buttons {
                if p.came || link.aboutOffers {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Back") { link.clearPairings() }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    // Linked, on either Mac: the family's mole, twice, hugging - the way the app marks every state
    // that has a picture (template-rendered, monochrome), centered over a Tahoe alert's button row.
    @ViewBuilder private func linked(_ p: LinkController.Pairing) -> some View {
        VStack(spacing: 6) {
            Image("MoleHug").renderingMode(.template).resizable().scaledToFit()
                .frame(height: 68).foregroundStyle(.secondary)
                .scaleEffect(hugIn ? 1 : 0.8).opacity(hugIn ? 1 : 0)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text("Linked with \(p.name)").font(.title3.weight(.semibold))
            Text(p.came ? "\(p.name) can now search this Mac." : "Searches here now include \(p.name).")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .onAppear { withAnimation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.35)) { hugIn = true } }
        .onDisappear { hugIn = false }
        HStack(spacing: 10) {
            if !p.came, !link.aboutOffers {
                Button { link.clearPairings() } label: { Text("Link Another").frame(maxWidth: .infinity) }
                    .modifier(AlertButton(prominent: false))
            }
            Button { dismiss() } label: { Text("Done").frame(maxWidth: .infinity) }
                .keyboardShortcut(.defaultAction)
                .modifier(AlertButton(prominent: true))
        }
        .controlSize(.large)
        .padding(.top, 10)
    }

    // The other Mac asked; type what it shows.
    @ViewBuilder private func typing(_ p: LinkController.Pairing) -> some View {
        let text = typed[p.id] ?? ""
        Text("Enter the code shown on \(p.name)").font(.headline)
        // The boxes show what is typed; the field underneath takes the keys (and a paste), clear
        // so its own caret and text never show. Digits only, six at most.
        CodeBoxes(digits: text, active: focused == p.id ? text.count : nil)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .overlay {
                TextField("", text: Binding(get: { typed[p.id] ?? "" }, set: { typed[p.id] = String(LinkPairing.normalize($0).prefix(6)) }))
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear).tint(.clear)
                    .focused($focused, equals: p.id)
                    .onSubmit { submit(p.id) }
                    .accessibilityLabel("Code")
                    .accessibilityIdentifier("link.code")
            }
            .onTapGesture { focused = p.id }
            .onAppear { typed[p.id] = ""; typedError[p.id] = nil; focused = p.id }
        if let e = typedError[p.id] { Text(e).font(.callout).foregroundStyle(.red) }
        buttons {
            Button("Decline") { link.declineRequest(p.id) }.keyboardShortcut(.cancelAction)
            Button("Link") { submit(p.id) }.keyboardShortcut(.defaultAction)
                .disabled(text.count != 6)
        }
    }
}

/// A Mac in the sheet's list: a checkbox while it is to be chosen, its picture, its name with what is going on under
/// it, and at the end the way to it, its code, or how it went.
private struct LinkSheetRow<Trailing: View>: View {
    let name: String
    let model: String
    /// The line under the name, and whether it is an error.
    let caption: (String, Bool)?
    var ticked: Binding<Bool>?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            if let ticked { Toggle(name, isOn: ticked).labelsHidden().toggleStyle(.checkbox) }
            Image(nsImage: MacPicture.of(model)).resizable().interpolation(.high).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1).truncationMode(.middle)
                if let (text, bad) = caption {
                    Text(text).font(.caption).foregroundStyle(bad ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .frame(height: LinkRowMetrics.content)
        .contentShape(Rectangle())
        .onTapGesture { ticked?.wrappedValue.toggle() }
        .listRowSeparator(.hidden)
    }
}

private enum LinkRowMetrics {
    static let content: CGFloat = 36
    /// With the list's own spacing round it.
    static let height: CGFloat = 44
}

/// The list of Macs. Tahoe's sheet is rounded and so is everything in it, and the system's
/// bordered list is a square box with a hard rule: there the list is drawn inset in a rounded
/// frame, at the code boxes' radius, and striped only once it has rows (the inset list's stripes
/// are rounded bars, and two of them sat under the line that says where to look). Before Tahoe it
/// is the bordered, striped list the system draws.
private struct LinkListFrame: ViewModifier {
    let empty: Bool
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content.listStyle(.inset).alternatingRowBackgrounds(empty ? .disabled : .enabled)
                .clipShape(shape).overlay { shape.strokeBorder(.separator) }
        } else {
            content.listStyle(.bordered).alternatingRowBackgrounds()
        }
    }
}

/// A Tahoe alert's button: Liquid Glass on macOS 26, the bordered pair before it.
private struct AlertButton: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

/// A pairing code as six boxes in two groups of three, the way macOS shows and asks for a
/// verification code. Liquid Glass on macOS 26; a quiet fill before it. `active` is the box the next
/// digit goes in, outlined in the accent colour while the field has focus.
private struct CodeBoxes: View {
    let digits: String
    var active: Int? = nil

    var body: some View {
        HStack(spacing: 16) {
            group(0); group(3)
        }
    }

    private func group(_ from: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(from ..< from + 3, id: \.self) { i in box(i) }
        }
    }

    private func box(_ i: Int) -> some View {
        let chars = Array(digits)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Text(i < chars.count ? String(chars[i]) : " ")
            .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
            .frame(width: 42, height: 54)
            .modifier(CodeBoxSurface(shape: shape))
            .overlay { if active == i { shape.strokeBorder(Color.accentColor, lineWidth: 2) } }
            .animation(.snappy(duration: 0.15), value: active)
    }
}

private struct CodeBoxSurface: ViewModifier {
    let shape: RoundedRectangle
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.quaternary, in: shape)
        }
    }
}

