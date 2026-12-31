import AppKit
import Network
import OmniKit
import OmniLink
import SwiftUI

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
                CenteredStatus(symbol: CenteredStatus.moleSad,
                               title: String(localized: "Unlinked on \(macName)", comment: "Main window, in place of a linked Mac's files: that Mac removed its link with this one. Placeholder: that Mac's name"),
                               subtitle: "", showSpinner: false,
                               action: (String(localized: "Try Again", comment: "Button under a message that a linked Mac could not be reached"), { link.retry(scope.peer) }))
            } else if !link.isOnline(scope.peer) {
                CenteredStatus(symbol: CenteredStatus.moleSleep,
                               title: String(localized: "\(macName) is offline", comment: "Main window, in place of a linked Mac's files: that Mac cannot be reached now. Placeholder: that Mac's name"),
                               subtitle: "", showSpinner: false,
                               action: (String(localized: "Try Again", comment: "Button under a message that a linked Mac could not be reached"), { link.retry(scope.peer) }))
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
                CenteredStatus(symbol: CenteredStatus.moleEmpty,
                               title: String(localized: "Nothing indexed here", comment: "Main window, in place of a list: a linked Mac's folder holds no indexed file"),
                               subtitle: "", showSpinner: false)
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
                failure = LinkController.describe(error, localized: true)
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
        case .kind: Text(place(c) != nil ? "--" : c.folder ? String(localized: "Folder", comment: "Kind column of a file list: the row is a folder") : (FileKind(rawValue: c.kind)?.singular ?? "--"))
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
        guard p.theyAllowHereOnly == true else {
            return (String(localized: "\(p.name) isn\u{2019}t sharing with this Mac", comment: "Main window, in place of a linked Mac's files: it is connected but does not let this Mac search it. Placeholder: that Mac's name"), "")
        }
        return (String(localized: "\(p.name) shares only on the same network", comment: "Main window, in place of a linked Mac's files: it lets this Mac search it only when both are on one network. Placeholder: that Mac's name"),
                String(localized: "On \(p.name), right-click \(link.name) and choose Allow from Other Networks.", comment: "Under \"… shares only on the same network\": what to do on the other Mac. First placeholder: the other Mac's name. Second: this Mac's name. \"Allow from Other Networks\" is a menu item of Omni's sidebar and must match its translation"))
    }

    /// "Connected through Studio".
    @MainActor private static func connected(_ link: LinkController, _ id: String) -> String {
        switch link.ways[id] {
        case .wifi: String(localized: "Connected over direct Wi-Fi", comment: "A linked Mac's status, in Settings > Linked Macs and the sidebar's tooltip")
        case .elsewhere: String(localized: "Connected over another network", comment: "A linked Mac's status: the two Macs are not on the same network")
        case .through(let v): String(localized: "Connected through \(link.name(of: v))", comment: "A linked Mac's status: another Mac carries the connection. Placeholder: that Mac's name")
        case .network, nil: String(localized: "Connected", comment: "A linked Mac's status: connected over the local network")
        }
    }

    /// The same, for a Mac not linked yet.
    @MainActor static func way(_ link: LinkController, _ w: LinkWay) -> String {
        switch w {
        case .network, .elsewhere: String(localized: "Nearby", comment: "Link a Mac sheet, at the end of a Mac's row: how it would be reached, here on the same network")
        case .wifi: String(localized: "Direct Wi-Fi", comment: "Link a Mac sheet, at the end of a Mac's row: it would be reached over a direct Wi-Fi link")
        case .through(let v): String(localized: "Through \(link.name(of: v))", comment: "Link a Mac sheet, at the end of a Mac's row: a linked Mac would connect the two. Placeholder: that Mac's name")
        }
    }

    @MainActor static func status(_ link: LinkController, _ p: LinkPeer) -> String {
        switch link.state(p.id) {
        case .online:
            guard !p.theyAllowSearch else { return connected(link, p.id) }
            return p.theyAllowHereOnly == true
                ? String(localized: "Shares only on the same network", comment: "A linked Mac's status: it lets this Mac search it only when both are on one network")
                : String(localized: "Not sharing with this Mac", comment: "A linked Mac's status: connected, but it does not let this Mac search it")
        case .connecting: return String(localized: "Connecting\u{2026}", comment: "A linked Mac's status: this Mac is reaching it")
        case .offline: return String(localized: "Offline", comment: "A linked Mac's status: it cannot be reached now")
        case .unlinked: return String(localized: "Unlinked on \(p.name)", comment: "A linked Mac's status: that Mac removed its link with this one. Placeholder: that Mac's name")
        }
    }
}
