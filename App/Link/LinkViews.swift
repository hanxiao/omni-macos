import AppKit
import Network
import OmniKit
import OmniLink
import SwiftUI

// MARK: - The Link a Mac window

/// Pairing (docs/notes/link.md, "Pairing"), laid out like Finder's Connect to Server: a list,
/// an address field, Cancel and a default button. Open on BOTH Macs: while it is open this Mac is
/// visible and accepts a request. The Mac that starts shows six digits; the other asks for them.
struct LinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var picked: String?
    @State private var typed = ""
    @State private var typedError: String?
    @FocusState private var codeFocused: Bool
    @State private var hugIn = false

    private var link: LinkController { model.link }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let req = link.incoming {
                incoming(req)
            } else if let name = link.incomingLinked {
                linked(name, "\(name) can now search this Mac.", again: nil)
            } else if let out = link.outgoing, out.linked {
                linked(out.name, "Searches here now include \(out.name).", again: { link.cancelPairing() })
            } else if let out = link.outgoing {
                outgoing(out)
            } else if let msg = link.incomingMessage {
                Text(msg).font(.headline)
                buttons { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            } else {
                choose
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { link.setWindowOpen(true) }
        .onDisappear { link.setWindowOpen(false) }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) { Spacer(); content() }.padding(.top, 4)
    }

    // Pick a Mac nearby, or type an address.
    @ViewBuilder private var choose: some View {
        @Bindable var link = model.link
        Text("Link a Mac").font(.headline)
        List(link.available, selection: $picked) { mac in
            Label(mac.name, systemImage: "desktopcomputer").tag(mac.id)
        }
        .modifier(NearbyListFrame(empty: link.available.isEmpty))
        .frame(height: 132)
        .overlay {
            if link.available.isEmpty {
                VStack(spacing: 8) {
                    if let issue = link.discoveryIssue {
                        Text(issue).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Open Link a Mac on the other Mac").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 12)
            }
        }
        .onChange(of: picked) { _, p in if p != nil { address = "" } }
        .onChange(of: link.available) { _, now in
            if let id = picked, !now.contains(where: { $0.id == id }) { picked = nil }
        }
        TextField("Name or address", text: $address)
            .textFieldStyle(.roundedBorder)
            .onChange(of: address) { _, a in if !a.isEmpty { picked = nil } }
            .onSubmit(start)
        Toggle("Allow linked Macs to search this Mac", isOn: $link.alsoShare)
        HStack(spacing: 8) {
            Text(link.port.map { "\(link.name) \u{00B7} port \(String($0))" } ?? link.name)
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Link", action: start).keyboardShortcut(.defaultAction)
                .disabled(!canStart)
        }
        .padding(.top, 4)
    }

    /// A picked Mac that has since gone from the list is not something to link with.
    private var canStart: Bool {
        if let id = picked { return link.available.contains { $0.id == id } }
        return !address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func start() {
        if let id = picked, let mac = link.available.first(where: { $0.id == id }) {
            link.pair(mac.endpoint, name: mac.name)
        } else if !address.trimmingCharacters(in: .whitespaces).isEmpty {
            link.pair(address: address)
        }
    }

    // This Mac asked: show the code, or how it went.
    @ViewBuilder private func outgoing(_ out: LinkController.Outgoing) -> some View {
        if let err = out.error {
            Text("Couldn\u{2019}t link with \(out.name)").font(.headline)
            Text(err).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            buttons {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Back") { link.cancelPairing() }.keyboardShortcut(.defaultAction)
            }
        } else if let code = out.code {
            Text("Enter this code on \(out.name)").font(.headline)
            CodeBoxes(digits: code)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(LinkPairing.display(code))
                .accessibilityIdentifier("link.shownCode")
            buttons { Button("Cancel") { link.cancelPairing() }.keyboardShortcut(.cancelAction) }
        } else {
            Text("Link a Mac").font(.headline)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting to \(out.name)\u{2026}").foregroundStyle(.secondary)
            }
            buttons { Button("Cancel") { link.cancelPairing() }.keyboardShortcut(.cancelAction) }
        }
    }

    // Linked, on either Mac: the family's mole, twice, hugging - the way the app marks every state
    // that has a picture (template-rendered, monochrome), centered over a Tahoe alert's button row.
    @ViewBuilder private func linked(_ name: String, _ detail: String, again: (() -> Void)?) -> some View {
        VStack(spacing: 6) {
            Image("MoleHug").renderingMode(.template).resizable().scaledToFit()
                .frame(height: 68).foregroundStyle(.secondary)
                .scaleEffect(hugIn ? 1 : 0.8).opacity(hugIn ? 1 : 0)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text("Linked with \(name)").font(.title3.weight(.semibold))
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .onAppear { withAnimation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.35)) { hugIn = true } }
        .onDisappear { hugIn = false }
        HStack(spacing: 10) {
            if let again {
                Button(action: again) { Text("Link Another").frame(maxWidth: .infinity) }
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
    @ViewBuilder private func incoming(_ req: IncomingPairing) -> some View {
        Text("Enter the code shown on \(req.name)").font(.headline)
        // The boxes show what is typed; the field underneath takes the keys (and a paste), clear
        // so its own caret and text never show. Digits only, six at most.
        CodeBoxes(digits: LinkPairing.normalize(typed), active: codeFocused ? LinkPairing.normalize(typed).count : nil)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .overlay {
                TextField("", text: $typed)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear).tint(.clear)
                    .focused($codeFocused)
                    .onSubmit(submit)
                    .onChange(of: typed) { _, t in
                        let d = String(LinkPairing.normalize(t).prefix(6))
                        if d != t { typed = d }
                    }
                    .accessibilityLabel("Code")
                    .accessibilityIdentifier("link.code")
            }
            .onTapGesture { codeFocused = true }
            .onAppear { typed = ""; typedError = nil; codeFocused = true }
        if let typedError { Text(typedError).font(.callout).foregroundStyle(.red) }
        buttons {
            Button("Decline") { link.declineIncoming(); typed = "" }.keyboardShortcut(.cancelAction)
            Button("Link", action: submit).keyboardShortcut(.defaultAction)
                .disabled(LinkPairing.normalize(typed).count != 6)
        }
    }

    private func submit() {
        typedError = link.submit(typed)
        if typedError != nil { typed = "" }
    }
}

// MARK: - Browsing a linked Mac

/// A linked Mac, or a folder on it, when the box is empty: its sources at the top, then folders
/// and files, read from that Mac's index over the link. The counterpart of FolderBrowser.
struct RemoteBrowser: View {
    @Environment(AppModel.self) private var model
    @Environment(\.controlActiveState) private var controlActive
    let scope: AppModel.LinkedScope

    @State private var children: [LinkWire.Child] = []
    @State private var loading = true
    @State private var failure: String?
    @State private var selected: String?
    @State private var sort: BrowserSort = .name
    @State private var ascending = true
    @State private var sortsClips = false
    /// Where the rows' last column ends, for `BrowserHeader`'s padding.
    @State private var rowCellsMaxX: CGFloat = 0

    private var link: LinkController { model.link }
    private var macName: String { link.name(of: scope.peer) }

    /// What a linked Mac's listing carries: the folder browser's columns that it can fill.
    private static let columns: [BrowserColumn] = [.kind, .dateModified, .size, .filesIndexed]

    /// Folders first, as in the folder browser, then the column's order.
    private var sorted: [LinkWire.Child] {
        children.sorted { a, b in
            if a.folder != b.folder { return a.folder }
            let result: Bool
            switch sort {
            case .column(.kind) where a.kind != b.kind: result = a.kind < b.kind
            case .column(.dateModified) where a.modified != b.modified: result = a.modified < b.modified
            case .column(.size) where a.size != b.size: result = a.size < b.size
            case .column(.filesIndexed) where a.files != b.files: result = a.files < b.files
            default: result = name(a).localizedStandardCompare(name(b)) == .orderedAscending
            }
            return ascending ? result : !result
        }
    }

    /// The source on screen, when it is one and not a folder inside one.
    private var here: LinkWire.Source? { link.sources[scope.peer]?.first { $0.key == scope.folder } }
    /// A row that is one of Omni's own places there.
    private func place(_ c: LinkWire.Child) -> LinkWire.Source? {
        c.folder ? link.sources[scope.peer]?.first { $0.key == c.path && $0.isOwn } : nil
    }

    private func name(_ c: LinkWire.Child) -> String {
        c.folder ? displayName(c.path) : (c.path as NSString).lastPathComponent
    }

    var body: some View {
        VStack(spacing: 0) {
            if link.state(scope.peer) == .unlinked {
                CenteredStatus(symbol: CenteredStatus.moleSad, title: "Unlinked on \(macName)", subtitle: "",
                               showSpinner: false, action: ("Try Again", { link.retry(scope.peer) }))
            } else if !link.isOnline(scope.peer) {
                CenteredStatus(symbol: CenteredStatus.moleSleep, title: "\(macName) is offline", subtitle: "",
                               showSpinner: false, action: ("Try Again", { link.retry(scope.peer) }))
            } else if let p = link.peer(scope.peer), !p.theyAllowSearch {
                CenteredStatus(symbol: CenteredStatus.moleSad, title: LinkedMacIcon.notSharing(link, p).title,
                               subtitle: LinkedMacIcon.notSharing(link, p).detail, showSpinner: false)
            } else if here?.kind == "screenshots" {
                ScreenTimeline(peer: scope.peer).id(scope.peer)
            } else if let failure {
                CenteredStatus(symbol: CenteredStatus.moleSad, title: failure, subtitle: "", showSpinner: false)
            } else if loading && children.isEmpty {
                Spacer(); ProgressView().controlSize(.small); Spacer()
            } else if children.isEmpty {
                CenteredStatus(symbol: CenteredStatus.moleEmpty, title: "Nothing indexed here", subtitle: "", showSpinner: false)
            } else {
                // The shared header, as a safe-area bar, exactly as over a folder on this Mac.
                list.columnHeader {
                    BrowserHeader(columns: Self.columns, sort: sort, ascending: ascending, rowCellsMaxX: rowCellsMaxX) { t in
                        // Names read A to Z, everything else newest or largest first.
                        if sort == t { ascending.toggle() } else { sort = t; ascending = t == .name }
                    }
                }
            }
        }
        .task(id: "\(scope.peer)|\(scope.folder ?? "")|\(here?.kind ?? "")|\(link.isOnline(scope.peer))") {
            guard here?.kind != "screenshots" else { return }
            // Newest first, as this Mac's own (FolderBrowser): a clip's name begins with its time.
            let clips = here?.kind == "clipboard"
            if clips != sortsClips { sort = .name; ascending = !clips; sortsClips = clips }
            await load()
            // What was just copied there is what one looks here for.
            while clips, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                await load(quiet: true)
                if !Task.isCancelled { await link.reloadSources(scope.peer) }   // its count in the sidebar
            }
        }
        .quickLookPreview(Binding(get: { model.previewURL },
                                  set: { if $0 != model.previewURL { model.previewURL = $0 } }))
    }

    private func load(quiet: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !quiet { loading = true; failure = nil }
        defer { if !Task.isCancelled { loading = false } }
        guard link.isOnline(scope.peer) else { children = []; return }
        if let folder = scope.folder {
            do {
                let listed = try await link.list(scope.peer, folder: folder)
                guard !Task.isCancelled else { return }
                if children != listed { children = listed }
                if failure != nil { failure = nil }
            } catch {
                // The user moved on: this load's end is not news. It landed after the new load had
                // cleared `failure`, and left the title "cancelled" over the folder they went to.
                guard !Task.isCancelled, !quiet else { return }
                failure = LinkController.describe(error)
            }
        } else {
            await link.reloadSources(scope.peer)
            guard !Task.isCancelled else { return }
            children = (link.sources[scope.peer] ?? []).map {
                LinkWire.Child(path: $0.key, folder: true, kind: $0.kind, modified: 0, size: 0, files: $0.files)
            }
        }
    }

    private func displayName(_ path: String) -> String {
        if let s = link.sources[scope.peer]?.first(where: { $0.key == path }) { return s.name }
        return (path as NSString).lastPathComponent
    }

    private func remote(_ c: LinkWire.Child) -> String { RemotePath.make(peer: scope.peer, path: c.path) }

    /// One cell, with the folder browser's "--" where a row has no value: a folder has no kind or
    /// size, a file no file count.
    @ViewBuilder private func cell(_ col: BrowserColumn, _ c: LinkWire.Child) -> some View {
        switch col {
        case .kind: Text(place(c) != nil ? "--" : c.folder ? "Folder" : (FileKind(rawValue: c.kind)?.singular ?? "--"))
        case .dateModified:
            Text(c.modified > 0 ? Date(timeIntervalSince1970: c.modified).formatted(date: .abbreviated, time: .shortened) : "--")
        case .size: Text(!c.folder && c.size > 0 ? ByteSize.file(c.size) : "--")
        case .filesIndexed: Text(c.folder ? c.files.formatted() : "--")
        default: Text("--")
        }
    }

    private var list: some View {
        List(sorted, id: \.path, selection: $selected) { c in
            let isSelected = selected == c.path
            let lit = isSelected && controlActive == .key
            HStack(spacing: 0) {
                Group {
                    if c.folder {
                        Image(systemName: place(c)?.symbol ?? (c.kind == "photos" ? "photo.on.rectangle.angled" : "folder.fill"))
                            .foregroundStyle(lit ? AnyShapeStyle(.white) : AnyShapeStyle(Color.accentColor))
                            .frame(width: BrowserMetrics.icon, height: BrowserMetrics.icon)
                    } else {
                        Thumbnail(path: remote(c), side: BrowserMetrics.icon, corner: 3)
                    }
                }
                .padding(.trailing, BrowserMetrics.iconGap)
                Text(name(c))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(lit ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                Spacer(minLength: 8)
                ForEach(Self.columns) { col in
                    cell(col, c)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(lit ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .modifier(ColumnSlot(col: col, alignment: col.alignment))
                }
            }
            .padding(.leading, BrowserMetrics.rowLead)
            .padding(.trailing, BrowserMetrics.rowTrail)
            .reportsCellsMaxX($rowCellsMaxX)
            .contentShape(RoundedRectangle(cornerRadius: BrowserMetrics.selectionRadius))
            .onTapGesture(count: 2) { activate(c) }
            .simultaneousGesture(TapGesture().onEnded { select(c) })
            .modifier(RemoteFileMenu(child: c, path: remote(c)))
            .listRowSeparator(.hidden)
            .listRowBackground(
                RoundedRectangle(cornerRadius: BrowserMetrics.selectionRadius)
                    .fill(BrowserMetrics.selectionFill(isSelected, key: controlActive == .key))
                    .padding(.horizontal, BrowserMetrics.selectionInset)
            )
            .listRowInsets(EdgeInsets())
        }
        .environment(\.defaultMinListRowHeight, BrowserMetrics.rowHeight)
        .modifier(SoftTopScrollEdge(underHeader: true))
        .alternatingRowBackgrounds()
        .listStyle(.inset)
    }

    private func select(_ c: LinkWire.Child) {
        selected = c.path
        if !c.folder { model.selectSingle(remote(c)) }
    }

    private func activate(_ c: LinkWire.Child) {
        if c.folder { model.enterLinkedMac(scope.peer, folder: c.path) } else { model.openResult(remote(c)) }
    }
}

/// The file menu on a linked Mac's file in the browser; a folder offers to search inside it.
private struct RemoteFileMenu: ViewModifier {
    @Environment(AppModel.self) private var model
    let child: LinkWire.Child
    let path: String
    func body(content: Content) -> some View {
        content.contextMenu {
            if child.folder {
                Button { model.enterLinkedMac(RemotePath.peer(of: path) ?? "", folder: child.path) } label: {
                    Label("Open", systemImage: "arrow.up.forward.app")
                }
                Button {
                    model.enterLinkedMac(RemotePath.peer(of: path) ?? "", folder: child.path)
                    SearchFieldFocus.focus()
                } label: { Label("Search in This Folder", systemImage: "magnifyingglass") }
            } else {
                FileMenuItems(path: path, kind: child.kind)
            }
        }
    }
}

// MARK: - Scope chip and fetch status

/// Where a search or a listing on a linked Mac is: "Studio › Documents › Taxes", each part a step
/// back up, the way a path bar is. The x leaves the linked Mac for this Mac and every linked Mac.
struct LinkedScopeChip: View {
    @Environment(AppModel.self) private var model
    let scope: AppModel.LinkedScope

    /// (title, folder to go to) from the Mac down to the folder on screen.
    private var crumbs: [(String, String?)] {
        let link = model.link
        var out: [(String, String?)] = [(link.name(of: scope.peer), nil)]
        guard let f = scope.folder else { return out }
        if let src = link.sources[scope.peer]?.first(where: { f == $0.key || f.hasPrefix($0.key + "/") }) {
            out.append((src.name, src.key))
            var path = src.key
            for part in f.dropFirst(src.key.count).split(separator: "/") {
                path += "/" + part
                out.append((String(part), path))
            }
        } else {
            out.append(((f as NSString).lastPathComponent, f))
        }
        return out
    }

    var body: some View {
        let online = model.link.isOnline(scope.peer)
        HStack(spacing: 6) {
            Image(systemName: LinkedMacIcon.symbol(model.link.model(of: scope.peer))).foregroundStyle(.secondary).frame(width: 18)
            ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                Button(c.0) { model.enterLinkedMac(scope.peer, folder: c.1) }
                    .buttonStyle(.plain)
                    .fontWeight(i == crumbs.count - 1 ? .medium : .regular)
                    .foregroundStyle(online ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button { model.leaveLinkedScope() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Search Everywhere")
                .accessibilityLabel("Search Everywhere")
        }
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

/// "Downloading report.pdf" while a linked Mac's file is fetched to open or preview.
struct RemoteFetchStatus: View {
    @Environment(AppModel.self) private var model
    @State private var fraction: Double = 0
    var body: some View {
        if let path = model.remoteOpening {
            HStack(spacing: 10) {
                ProgressView(value: fraction).frame(width: 120)
                Text("Downloading \u{201C}\((path as NSString).lastPathComponent)\u{201D}")
                    .lineLimit(1).truncationMode(.middle)
                Button("Cancel") { model.cancelRemoteOpen() }.buttonStyle(.borderless)
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassChip(interactive: true).chipShadow()
            .padding(.bottom, 14)
            .task(id: path) {
                // From nothing: the bar kept the last fetch's fraction until this one's first slice.
                fraction = 0
                while !Task.isCancelled {
                    fraction = RemoteFiles.shared.fraction(path) ?? fraction
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }
    }
}

extension LinkWire.Source {
    /// One of Omni's own places on that Mac, not a folder or an album of its user's.
    var isOwn: Bool { kind == "clipboard" || kind == "screenshots" }
    /// As this Mac's own rows draw them.
    var symbol: String {
        switch kind {
        case "photos": return "photo.on.rectangle.angled"
        case "clipboard": return "list.clipboard"
        case "screenshots": return "camera.viewfinder"
        default: return "folder"
        }
    }
}

enum LinkedMacIcon {
    static func symbol(_ model: String) -> String {
        model.contains("Book") ? "laptopcomputer" : "desktopcomputer"
    }

    /// Why a connected Mac shows nothing, and what turns it on there.
    @MainActor static func notSharing(_ link: LinkController, _ p: LinkPeer) -> (title: String, detail: String) {
        guard p.theyAllowHereOnly == true else { return ("\(p.name) isn\u{2019}t sharing with this Mac", "") }
        return ("\(p.name) shares only on the same network",
                "On \(p.name), right-click \(link.name) and choose Allow from Other Networks.")
    }

    @MainActor static func status(_ link: LinkController, _ p: LinkPeer) -> String {
        switch link.state(p.id) {
        case .online:
            guard !p.theyAllowSearch else { return "Connected" }
            return p.theyAllowHereOnly == true ? "Shares only on the same network" : "Not sharing with this Mac"
        case .connecting: return "Connecting\u{2026}"
        case .offline: return "Offline"
        case .unlinked: return "Unlinked on \(p.name)"
        }
    }
}

/// The list of Macs nearby. Tahoe's sheet is rounded and so is everything in it, and the system's
/// bordered list is a square box with a hard rule: there the list is drawn inset in a rounded
/// frame, at the code boxes' radius, and striped only once it has rows (the inset list's stripes
/// are rounded bars, and two of them sat under the line that says where to look). Before Tahoe it
/// is the bordered, striped list the system draws.
private struct NearbyListFrame: ViewModifier {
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

