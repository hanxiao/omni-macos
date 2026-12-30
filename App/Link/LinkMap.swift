import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The linked Macs, how they are connected and which way each may search, for Settings > Linked Macs
/// (docs/notes/link.md, "The map"). Laid out by how many connections away a Mac is: this one, the Macs it
/// reaches, the ones it reaches through them.
struct LinkMap: Equatable {
    struct Mac: Identifiable, Equatable {
        enum State { case here, online, offline, offered }
        var id: String
        var name: String
        var model: String
        var note: String
        var state: State
        /// How many connections away.
        var column: Int
        /// The one it is reached through, to be placed beside it.
        var beside: String?
    }
    /// A connection between two Macs, `a` in the earlier column. Forward is from `a` to `b`: `a` may search `b`.
    struct Wire: Equatable {
        var a: String, b: String
        var up: Bool
        var forward: Bool, back: Bool
    }
    var macs: [Mac] = []
    var wires: [Wire] = []
    /// From this Mac to the selected one, and what each may do.
    var route: [String] = []
    var out = false, back = false

    static let icon: CGFloat = 60
    static let row: CGFloat = 116
    private var columns: Int { (macs.map(\.column).max() ?? 0) + 1 }
    var height: CGFloat { CGFloat(max(1, (0 ..< columns).map { c in macs.count { $0.column == c } }.max() ?? 1)) * Self.row + 24 }

    /// The middle of each Mac's picture. A Mac reached through another is level with it where there is room.
    func places(_ size: CGSize) -> [String: CGPoint] {
        var out: [String: CGPoint] = [:]
        let n = columns, step = min(size.width / CGFloat(n), 190), left = (size.width - step * CGFloat(n)) / 2
        for c in 0 ..< n {
            let here = macs.filter { $0.column == c }
            let order = here.enumerated().sorted { x, y in
                let a = x.element.beside.flatMap { out[$0]?.y } ?? 0, b = y.element.beside.flatMap { out[$0]?.y } ?? 0
                return a == b ? x.offset < y.offset : a < b
            }.map(\.element)
            let total = CGFloat(order.count) * Self.row
            var next = (size.height - total) / 2 + Self.row / 2
            for (i, m) in order.enumerated() {
                let want = m.beside.flatMap { out[$0]?.y } ?? next
                let last = size.height - (size.height - total) / 2 - Self.row / 2 - CGFloat(order.count - 1 - i) * Self.row
                let y = min(max(want, next), max(last, next))
                out[m.id] = CGPoint(x: left + step * (CGFloat(c) + 0.5), y: y - 16)
                next = y + Self.row
            }
        }
        return out
    }
}

/// LIGHT MOVES TO THE MAC THAT IS SEARCHED, blue from this Mac and green to it, and a connection that another Mac
/// carries runs through that Mac. The selected pair is in colour; the others' lights are grey.
struct LinkMapView: View {
    let map: LinkMap
    @Binding var selection: String?
    /// Settings can keep this pane alive behind another one.
    var isVisible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var active
    @State private var appeared = Date()

    static let outward = Color.blue, inward = Color.green

    var body: some View {
        GeometryReader { geo in
            let at = map.places(geo.size)
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(minimumInterval: 1 / 60, paused: !isVisible || reduceMotion || active == .inactive)) { now in
                    Canvas { ctx, _ in draw(ctx, at, now.date.timeIntervalSinceReferenceDate, max(0, now.date.timeIntervalSince(appeared))) }
                        // ONE PICTURE OF THE WHOLE MAP, THE SAME SIZE IN EVERY FRAME. By itself the drawing gets a layer
                        // the size of what is drawn, to the next 16 points, and a light's glow near the far end of a
                        // line is drawn 12 points past it: for a quarter of a second in every 1.7 the layer is 16 points
                        // wider on each side. In Settings its new place and its new picture came a frame apart, and the
                        // whole drawing stood 16 points to the side for that frame, twice for every light (Han,
                        // 2026-12-30: "that animation flitter sometime"; link.md, "The map").
                        .drawingGroup()
                }
                .accessibilityHidden(true)
                ForEach(map.macs) { mac in
                    if let p = at[mac.id] {
                        LinkMapMac(mac: mac, selected: selection == mac.id) { if mac.state != .here { selection = mac.id } }
                            .position(x: p.x, y: p.y + 16)
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.2), value: map.macs)
        }
        .frame(height: map.height)
        .contentShape(Rectangle())
        .onChange(of: isVisible) { _, v in if v { appeared = Date() } }
    }

    // MARK: - Drawing

    private static let tube: CGFloat = 11, lane: CGFloat = 2.6
    private static let gap: CGFloat = 78, tail: CGFloat = 40, speed: CGFloat = 46

    /// One connection's line from picture to picture.
    private func line(_ a: CGPoint, _ b: CGPoint, offset d: CGFloat = 0) -> Path {
        let edge = LinkMap.icon / 2 + 8
        var p = Path()
        if abs(a.x - b.x) < 1 {     // two Macs of one column: round the side
            let x = a.x + edge, out = 26 + d
            p.move(to: CGPoint(x: x, y: a.y + d)); p.addCurve(to: CGPoint(x: x, y: b.y - d), control1: CGPoint(x: x + out, y: a.y + d), control2: CGPoint(x: x + out, y: b.y - d))
            return p
        }
        let s = CGPoint(x: a.x + edge, y: a.y + d), e = CGPoint(x: b.x - edge, y: b.y + d), m = (e.x - s.x) * 0.5
        p.move(to: s)
        p.addCurve(to: e, control1: CGPoint(x: s.x + m, y: s.y), control2: CGPoint(x: e.x - m, y: e.y))
        return p
    }

    private func length(_ p: Path) -> CGFloat {
        var n: CGFloat = 0, last: CGPoint?
        for i in 0 ... 24 {
            let q = point(p, CGFloat(i) / 24) ?? .zero
            if let last { n += hypot(q.x - last.x, q.y - last.y) }
            last = q
        }
        return n
    }

    private func draw(_ ctx: GraphicsContext, _ at: [String: CGPoint], _ t: Double, _ since: Double) {
        let onRoute = Set(zip(map.route, map.route.dropFirst()).map { [$0, $1].sorted().joined(separator: "|") })
        // The lines grow out of this Mac when the pane opens.
        let grown: (Int) -> CGFloat = { column in
            reduceMotion ? 1 : CGFloat(min(1, max(0, (since - 0.1 - Double(column) * 0.18) / 0.45)))
        }
        for w in map.wires {
            guard let a = at[w.a], let b = at[w.b], let from = map.macs.first(where: { $0.id == w.a }) else { continue }
            let ease = 1 - pow(1 - grown(from.column), 3)
            guard ease > 0 else { continue }
            let path = line(a, b).trimmedPath(from: 0, to: ease)
            let selected = onRoute.contains([w.a, w.b].sorted().joined(separator: "|"))
            if w.up {
                let glass = path.strokedPath(StrokeStyle(lineWidth: Self.tube, lineCap: .round))
                ctx.fill(glass, with: .color(.primary.opacity(selected ? 0.085 : 0.05)))
                ctx.stroke(glass, with: .color(.primary.opacity(selected ? 0.10 : 0.06)), lineWidth: 0.5)
            } else {
                ctx.stroke(path, with: .color(.primary.opacity(0.18)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.1, 7]))
            }
            guard w.up, ease == 1, !selected else { continue }
            if w.forward { lights(ctx, [line(a, b, offset: -Self.lane)], .secondary, 0.45, t, along: true) }
            if w.back { lights(ctx, [line(a, b, offset: Self.lane)], .secondary, 0.45, t, along: false) }
        }
        let stops = map.route.compactMap { at[$0] }
        guard stops.count == map.route.count, stops.count > 1, grown(stops.count - 1) == 1 else { return }
        let legs = { (d: CGFloat) in zip(stops, stops.dropFirst()).map { line($0, $1, offset: d) } }
        if map.out { lights(ctx, legs(-Self.lane), Self.outward, 1, t, along: true) }
        if map.back { lights(ctx, legs(Self.lane), Self.inward, 1, t, along: false) }
    }

    /// Lights along `legs`, one after another as one way: what goes in at a Mac comes out on its other side.
    private func lights(_ ctx: GraphicsContext, _ legs: [Path], _ color: Color, _ strength: Double, _ t: Double, along: Bool) {
        let lengths = legs.map(length), through = LinkMap.icon + 16
        let total = lengths.reduce(0, +) + through * CGFloat(legs.count - 1)
        guard total > 1 else { return }
        var start: CGFloat = 0
        for (leg, n) in zip(legs, lengths) {
            defer { start += n + through }
            /// A place on the whole way, from the end the light starts at, as a fraction of this leg.
            let here: (CGFloat) -> CGFloat = { ((along ? $0 : total - $0) - start) / n }
            if reduceMotion {
                var s = Self.gap / 4
                while s < total {
                    let f = here(s)
                    if f > 0.04, f < 0.96 { chevron(ctx, leg, f, n, color.opacity(strength), along) }
                    s += Self.gap / 3
                }
                continue
            }
            var head = CGFloat((t * Double(Self.speed)).truncatingRemainder(dividingBy: Double(Self.gap)))
            while head < total + Self.tail {
                // One stroke a leg, its gradient from the tail to the head, and out before the leg's own ends.
                let from = here(head - Self.tail), to = here(head), lo = max(0, min(from, to)), hi = min(1, max(from, to))
                if hi > lo, let p0 = point(leg, along ? lo : hi), let p1 = point(leg, along ? hi : lo) {
                    let stops = (0 ... 8).map { k -> Gradient.Stop in
                        let u = CGFloat(k) / 8, f = along ? lo + (hi - lo) * u : hi - (hi - lo) * u
                        let bright = pow(Double(max(0, min(1, (f - from) / (to - from)))), 1.8), edge = Double(min(1, min(f, 1 - f) * n / 9))
                        return .init(color: color.opacity(strength * bright * max(0, edge)), location: u)
                    }
                    ctx.stroke(leg.trimmedPath(from: lo, to: hi), with: .linearGradient(Gradient(stops: stops), startPoint: p0, endPoint: p1),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                let f = here(head)
                if f > 0, f < 1, strength == 1, let p = point(leg, f) {
                    var glow = ctx
                    glow.addFilter(.blur(radius: 4))
                    glow.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(color.opacity(0.55 * Double(min(1, min(f, 1 - f) * n / 9)))))
                }
                head += Self.gap
            }
        }
    }

    private func point(_ p: Path, _ f: CGFloat) -> CGPoint? { p.trimmedPath(from: 0, to: max(0.0001, min(1, f))).currentPoint }

    /// Standing still, a light is a mark that points.
    private func chevron(_ ctx: GraphicsContext, _ leg: Path, _ f: CGFloat, _ n: CGFloat, _ color: Color, _ along: Bool) {
        let d = 3 / n
        guard let a = point(leg, f - d), let b = point(leg, f + d) else { return }
        let (tail, tip) = along ? (a, b) : (b, a), r = atan2(tip.y - tail.y, tip.x - tail.x)
        var p = Path()
        p.move(to: CGPoint(x: tip.x - 3.6 * cos(r + 0.7), y: tip.y - 3.6 * sin(r + 0.7))); p.addLine(to: tip)
        p.addLine(to: CGPoint(x: tip.x - 3.6 * cos(r - 0.7), y: tip.y - 3.6 * sin(r - 0.7)))
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
    }
}

/// A Mac on the map: its own picture, selected as an icon in Finder is.
private struct LinkMapMac: View {
    let mac: LinkMap.Mac
    let selected: Bool
    let select: () -> Void
    @Environment(\.controlActiveState) private var active

    var body: some View {
        let dim = mac.state == .offline || mac.state == .offered
        Button(action: select) {
            VStack(spacing: 2) {
                Image(nsImage: MacPicture.of(mac.model)).resizable().interpolation(.high)
                    .frame(width: LinkMap.icon, height: LinkMap.icon)
                    .saturation(dim ? 0 : 1).opacity(dim ? 0.45 : 1)
                Text(mac.name).font(.callout).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(selected && active != .inactive ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .padding(.horizontal, 7).padding(.vertical, 1.5)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(active == .inactive ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor))
                        }
                    }
                Text(mac.note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 136, height: LinkMap.row - 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mac.name)
        .accessibilityLabel("\(mac.name), \(mac.note)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The system's picture of a Mac model, by its identifier ("Mac15,14"), as Finder and AirDrop show it.
@MainActor enum MacPicture {
    private static var known: [String: NSImage] = [:]
    static func of(_ model: String) -> NSImage {
        if let i = known[model] { return i }
        let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil).flatMap { $0.isDynamic ? nil : $0 }
            ?? UTType(model.contains("Book") ? "com.apple.macbook" : "com.apple.mac") ?? .data
        let i = NSWorkspace.shared.icon(for: type)
        known[model] = i
        return i
    }
}
