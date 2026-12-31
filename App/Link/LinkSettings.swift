import OmniLink
import SwiftUI

/// Settings > Linked Macs: the map, what the selected Mac and this one may do on each other, and whether this Mac
/// connects others. EACH MAC SETS WHAT IS ALLOWED ON IT and no more (Han, 2026-12-26): the other one's side is shown,
/// from what it last said.
struct LinkedMacsTab: View {
    let isVisible: Bool
    @Environment(AppModel.self) private var model
    @State private var picked: String?
    @State private var confirmUnlink = false

    private var link: LinkController { model.link }

    /// Something is always selected, where there is anything to select.
    private var selection: String? {
        if let picked, link.peer(picked) != nil || link.offers.contains(where: { $0.id == picked }) { return picked }
        return (link.peers.first { link.isOnline($0.id) } ?? link.peers.first)?.id ?? link.offers.first?.id
    }

    var body: some View {
        @Bindable var link = model.link
        Form {
            if link.peers.isEmpty && link.offers.isEmpty {
                Section {
                    LabeledContent("No linked Macs") { Button("Link a Mac\u{2026}") { link.openWindow() } }
                }
            } else {
                Section {
                    LinkMapView(map: map, selection: Binding(get: { selection }, set: { picked = $0 }), isVisible: isVisible)
                        .overlay(alignment: .topTrailing) {
                            Button { link.openWindow() } label: { Image(systemName: "plus").frame(width: 20, height: 20).contentShape(Rectangle()) }
                                .buttonStyle(.borderless).help("Link a Mac").accessibilityLabel("Link a Mac")
                        }
                }
                if let id = selection, let p = link.peer(id) {
                    linked(p)
                } else if let o = link.offers.first(where: { $0.id == selection }) {
                    Section(o.name) {
                        LabeledContent("\(link.name(of: o.via)) can connect this Mac with it") { Button("Link\u{2026}") { link.link(o) } }
                    }
                }
            }
            Section {
                Toggle("Relay for linked Macs", isOn: $link.relaysForOthers)
                Toggle("Link relayed Macs without a code", isOn: $link.linksOffered)
            } header: { Text("This Mac") } footer: {
                Text("A relay lets the Macs linked with it reach each other. It can\u{2019}t read what they send. Without a code, any Mac linked with a relay can link with this one.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfLinkSelect)) { note in
            let name = note.object as? String
            picked = link.peers.first { $0.name == name }?.id ?? link.offers.first { $0.name == name }?.id
        }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.dismissSheetsForQuit)) { _ in confirmUnlink = false }
    }

    // MARK: - The selected Mac

    private static let column: CGFloat = 132

    @ViewBuilder private func linked(_ p: LinkPeer) -> some View {
        let id = p.id, ways = link.relays(for: id), online = link.isOnline(id)
        Section {
            HStack(spacing: 0) {
                Text("Allowed to").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                who(LinkMapView.outward, String(localized: "This Mac", comment: "Settings > Linked Macs: heading of the column of what this Mac may do on the selected Mac"))
                who(LinkMapView.inward, p.name)
            }
            row("Search the other Mac", p.theyAllowSearch || p.theyAllowHereOnly == true, p, p.allowSearch, always: true) { link.setAllowSearch(id, $0) }
            row("Open its files", p.theyAllowFetch, p, p.allowFetch) { link.setAllowFetch(id, $0) }
            row("See its clipboard history", p.theyAllowClipboard == true, p, p.allowClipboard == true) { link.setAllowClipboard(id, $0) }
            row("Do so from other networks", p.theyAllowElsewhere, p, p.allowElsewhere == true) { link.setAllowElsewhere(id, $0) }
            if !ways.isEmpty || p.route != nil {
                Picker("Connection", selection: Binding(get: { p.route ?? "" }, set: { link.setRoute(id, $0.isEmpty ? nil : $0) })) {
                    Text("Automatic").tag("")
                    Text("Direct only").tag(LinkPeer.directly)
                    // The one chosen, too, while it is away.
                    ForEach(link.peers.filter { q in q.id == p.route || ways.contains { $0.id == q.id } }) { Text("Through \($0.name)").tag($0.id) }
                }
            }
            HStack(spacing: 10) {
                Text("Linked")
                Spacer()
                Text(p.linkedAt.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                if !online { Button("Reconnect") { link.retry(id) }.controlSize(.small).disabled(link.state(id) == .connecting) }
                Button("Unlink\u{2026}", role: .destructive) { confirmUnlink = true }.controlSize(.small)
                    .confirmationDialog("Unlink \u{201C}\(p.name)\u{201D}?", isPresented: $confirmUnlink) {
                        Button("Unlink", role: .destructive) {
                            if model.linkedScope?.peer == id { model.leaveLinkedScope() }
                            link.unlink(id)
                        }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        } header: {
            HStack {
                Text(p.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(LinkedMacIcon.status(link, p)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// A column's Mac, with the colour of its light on the map.
    private func who(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 10, height: 3)
            Text(name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }
        .frame(width: Self.column)
        .help(name)
    }

    /// `theirs`: what this Mac may do there, nil when that Mac has not said. Off everywhere without Search.
    private func row(_ title: LocalizedStringKey, _ theirs: Bool?, _ p: LinkPeer, _ mine: Bool, always: Bool = false, _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 0) {
            Text(title)
            Spacer(minLength: 8)
            Group {
                if let theirs {
                    Image(systemName: theirs ? "checkmark" : "minus")
                        .foregroundStyle(theirs ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .accessibilityLabel(theirs ? "This Mac: yes" : "This Mac: no")
                } else {
                    Color.clear
                }
            }
            .frame(width: Self.column, height: 16).contentShape(Rectangle())
            .help("Set on \(p.name)")
            Toggle(title, isOn: Binding(get: { mine }, set: set)).labelsHidden().toggleStyle(.checkbox)
                .disabled(!always && !p.allowSearch)
                .frame(width: Self.column)
        }
    }

    // MARK: - The map

    private var map: LinkMap {
        let me = link.thisID ?? "", here = String(localized: "This Mac", comment: "Settings > Linked Macs, the map: the line under this Mac's own picture")
        var m = LinkMap()
        m.macs = [.init(id: me, name: link.name, model: link.model, note: here, state: .here, column: 0)]
        for p in link.peers {
            let state = link.state(p.id), way = link.ways[p.id], via: String? = if case .through(let v) = way { v } else { nil }
            let note = switch state {
            case .online:
                via.map { String(localized: "Through \(link.name(of: $0))", comment: "Linked Macs map, under a Mac's picture: it is reached through another Mac. Placeholder: that Mac's name") }
                    ?? (link.relays[p.id] != nil ? String(localized: "Relay", comment: "Linked Macs map, under a Mac's picture: this Mac carries connections for others (a noun)")
                        : way == .wifi ? String(localized: "Direct Wi-Fi", comment: "Linked Macs map, under a Mac's picture: connected over a direct Wi-Fi link between the two Macs")
                        : String(localized: "Connected", comment: "Linked Macs map, under a Mac's picture: connected over the local network"))
            case .connecting: String(localized: "Connecting\u{2026}", comment: "Linked Macs map, under a Mac's picture: this Mac is reaching it")
            case .offline: String(localized: "Offline", comment: "Linked Macs map, under a Mac's picture: that Mac cannot be reached now")
            case .unlinked: String(localized: "Unlinked", comment: "Linked Macs map, under a Mac's picture: that Mac removed its link with this one")
            }
            m.macs.append(.init(id: p.id, name: p.name, model: p.model, note: note, state: state == .online ? .online : .offline,
                                column: via == nil ? 1 : 2, beside: via))
            if via == nil {
                m.wires.append(.init(a: me, b: p.id, up: state == .online, forward: p.theyAllowSearch, back: p.allowSearch))
            }
        }
        for o in link.offers {
            m.macs.append(.init(id: o.id, name: o.name, model: o.model,
                                note: String(localized: "Not linked", comment: "Linked Macs map, under a Mac's picture: a Mac that a linked Mac could connect this one with, not linked yet"),
                                state: .offered, column: 2, beside: o.via))
        }
        // The connections of the relays, as they tell them.
        for (relay, macs) in link.relays.sorted(by: { $0.key < $1.key }) {
            for other in macs where other.online && m.macs.contains(where: { $0.id == other.id }) {
                guard !m.wires.contains(where: { Set([$0.a, $0.b]) == Set([relay, other.id]) }) else { continue }
                m.wires.append(.init(a: relay, b: other.id, up: true, forward: other.searched, back: other.searches))
            }
        }
        if let id = selection, let p = link.peer(id), link.isOnline(id) {
            let via: String? = if case .through(let v) = link.ways[id] { v } else { nil }
            m.route = [me] + [via].compactMap { $0 } + [id]
            m.out = p.theyAllowSearch
            m.back = p.allowSearch && (via == nil || p.allowElsewhere == true)
        }
        return m
    }
}
