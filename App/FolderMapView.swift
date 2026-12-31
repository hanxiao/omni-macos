import SwiftUI
import AppKit
import OmniKit

/// THE FOLDER MAP: every indexed file under a folder, near the files it is like. Drawn as a map is: land where the
/// files are, a name on each place that says what is there, and pictures of the files themselves as far as there is
/// room. Zoomed in, a place gives way to the places inside it, and near enough every file has its icon and name.
///
/// It says nothing by color. File types had one each, with a legend: five hues that told a photo from a note, which
/// a picture of the photo does, and not what either was about (ui.md, "The folder map as a map").
///
/// It only reads vectors the index holds. The ground is the GPU's (`MapSurface`); names, pictures and the pointer's
/// own marks are SwiftUI over it, placed by the same camera.
struct FolderMapView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let folderName: String

    /// 1 is the whole map in the pane. `center` is nil in its middle.
    @State private var zoom: CGFloat = 1
    @State private var center: SIMD2<Float>?
    @State private var detail = FolderMap.Detail()
    @State private var hovered: Int?                    // a row of the projection
    @State private var hoveredName: Int?                // into the map's places
    @State private var lastPointer = CGPoint.zero
    @State private var chosen: Int?                     // clicked: it and the files nearest to it are shown, the rest steps back
    @State private var arrived = false
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    @State private var scroller = ScrollZoomCatcher()

    private static let zooms: ClosedRange<CGFloat> = 0.6 ... 60
    private static let zoomStep: CGFloat = 1.6
    private static let margin: CGFloat = 44
    static let pictureSide: CGFloat = 40

    private var map: FolderMap? { model.folderMap }
    private var settle: Animation? { reduceMotion ? nil : .smooth(duration: 0.45) }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                if let map, !map.positions.isEmpty {
                    let c = camera(map, size), chosen = held(chosen, in: map)
                    MapCanvas(map: map, version: model.projectionGeneration, files: model.folderProjection, detail: detail.fitting(map),
                              hovered: held(hovered, in: map), hoveredName: hoveredName.flatMap { map.places.indices.contains($0) ? $0 : nil },
                              chosen: chosen.map { [$0] + neighbors(of: $0) } ?? [],
                              ink: .of(scheme, dots: map.positions.count, quiet: chosen != nil), dotRadius: Self.dotRadius(map.positions.count, zoom: zoom),
                              center: c.center, logScale: log2(c.scale), travel: { go(to: $0, in: size) })
                        .opacity(arrived ? 1 : 0)
                        .task(id: DetailKey(map: model.projectionGeneration, camera: c, size: size, fit: fitScale(map, size))) { await lookCloser(map, size) }
                } else if !model.folderProjectionFitting {
                    CenteredStatus(symbol: "map", title: String(localized: "No files to map", comment: "Empty state of the folder map: the folder has no indexed file to draw"), subtitle: "").allowsHitTesting(false)
                }
                GlassGroup {
                    ZStack {
                        caption.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        zoomControls(size).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                    .padding(Design.gapLarge)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            // ONE DRAG FOR BOTH: a tap gesture beside it is swallowed. A press that hardly moved is a click.
            .gesture(DragGesture(minimumDistance: 0)
                .updating($drag) { v, s, _ in s = v.translation }
                .onEnded { v in
                    if hypot(v.translation.width, v.translation.height) < 4 { click(v.location, in: size) }
                    else if let map { center = camera(map, size, drag: v.translation).center }
                })
            .simultaneousGesture(MagnifyGesture()
                .updating($pinch) { v, s, _ in s = v.magnification }
                .onEnded { v in zoom = clamp(zoom * v.magnification) })
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    // The pointer moves at 120 Hz, and the glass over the map is composited again with each
                    // change of this view: 3 points of travel is the least that asks what is under it.
                    guard hypot(p.x - lastPointer.x, p.y - lastPointer.y) >= 3 else { return }
                    lastPointer = p
                    point(at: p, in: size)
                case .ended: hovered = nil; hoveredName = nil
                }
            }
            .contextMenu {
                if let h = hovered, model.folderProjection.indices.contains(h) {
                    FileMenuItems(path: model.folderProjection[h].path, kind: model.folderProjection[h].kind)
                }
            }
            .background(MapWindowProbe { scroller.window = $0 })
            .onAppear {
                scroller.vizFrame = geo.frame(in: .global)
                scroller.onScroll = { at, f, size in zoom(by: f, about: at, in: size) }
                scroller.install()
            }
            .onChange(of: geo.frame(in: .global)) { _, frame in scroller.vizFrame = frame }
            .onDisappear { scroller.remove() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Map of \(folderName), \(model.folderProjection.count) files",
                                     comment: "Plural. One: \"Map of Documents, 1 file\". Accessibility label of the folder map: the folder's name and how many files it draws"))
            .onReceive(NotificationCenter.default.publisher(for: .omniPerfMap)) { perf($0.object as? String ?? "", in: size) }
        }
        .onChange(of: model.selectedFolderForViz) { zoom = 1; center = nil; clear() }
        // A refit gives every row to another file: what is held by row goes with the old map, the camera stays.
        .onChange(of: model.projectionGeneration) { clear(); arrive() }
        .onAppear { arrive() }
        // The map has a Quick Look panel of its own: the results list, which has the other, is never up with it.
        .quickLookPreview(Binding(get: { model.previewURL }, set: { if $0 != model.previewURL { model.previewURL = $0 } }))
    }

    private func clear() { hovered = nil; hoveredName = nil; chosen = nil; detail = .init() }
    /// A row held from the map before this one is none of this one's: `clear` runs after the body that drew the new
    /// map (`FolderMap.Detail.fitting`), and a file chosen in a folder of 4,000 was asked of one of 12.
    private func held(_ row: Int?, in map: FolderMap) -> Int? {
        row.flatMap { map.positions.indices.contains($0) && model.folderProjection.indices.contains($0) ? $0 : nil }
    }
    private func arrive() {
        arrived = false
        if map != nil { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) { arrived = true } }
    }

    // MARK: The camera

    private func clamp(_ z: CGFloat) -> CGFloat { min(max(z, Self.zooms.lowerBound), Self.zooms.upperBound) }

    /// Points to a unit of the map with all of it in the pane.
    private func fitScale(_ m: FolderMap, _ size: CGSize) -> CGFloat {
        let e = m.bounds.extent
        return max(1e-6, min((size.width - 2 * Self.margin) / CGFloat(e.x), (size.height - 2 * Self.margin) / CGFloat(e.y)))
    }
    private func camera(_ m: FolderMap, _ size: CGSize, drag moved: CGSize? = nil) -> MapCamera {
        let scale = fitScale(m, size) * clamp(zoom * pinch), d = moved ?? drag
        return MapCamera(center: (center ?? m.bounds.center) - SIMD2(Float(d.width / scale), Float(d.height / scale)), scale: scale)
    }
    private func zoom(by f: CGFloat, about at: CGPoint, in size: CGSize) {
        guard let map else { return }
        let was = camera(map, size), under = was.map(at, in: size), next = clamp(zoom * f)
        guard next != zoom else { return }
        zoom = next
        let now = camera(map, size)
        center = now.center + (under - now.map(at, in: size))   // what is under the pointer stays there
    }
    private func step(_ f: CGFloat) { withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { zoom = clamp(zoom * f) } }
    private func whole() { withAnimation(settle) { zoom = 1; center = nil } }
    /// To a place, near enough for the places inside it.
    private func go(to place: Int, in size: CGSize) {
        guard let map, map.places.indices.contains(place) else { return }
        let p = map.places[place]
        withAnimation(settle) { center = p.at; zoom = clamp(max(zoom * 1.5, p.level == 0 ? 2.6 : p.level == 1 ? 5.2 : 10)) }
    }

    // MARK: What there is room for

    /// The detail is worked out for a step of the zoom and a part of the map around the pane, not for each frame of
    /// a gesture; between two steps the distances only grow.
    private struct DetailKey: Hashable {
        var map: Int, step: Int, x: Int, y: Int, w: Int, h: Int
        init(map: Int, camera: MapCamera, size: CGSize, fit: CGFloat) {
            self.map = map
            step = Self.step(camera.scale / fit)
            let s = fit * pow(2, CGFloat(step) / 2)
            x = Int((CGFloat(camera.center.x) * s / max(size.width / 4, 1)).rounded()); y = Int((CGFloat(camera.center.y) * s / max(size.height / 4, 1)).rounded())
            w = Int(size.width / 40); h = Int(size.height / 40)
        }
        static func step(_ zoom: CGFloat) -> Int { Int((log2(zoom) * 2).rounded(.down)) }
    }

    private func lookCloser(_ map: FolderMap, _ size: CGSize) async {
        let c = camera(map, size), fit = fitScale(map, size), z = pow(2, CGFloat(DetailKey.step(c.scale / fit)) / 2), scale = Float(fit * z)
        let reach = SIMD2(Float(size.width), Float(size.height)) / scale * 0.72, level = FolderMap.level(zoom: Double(c.scale / fit))
        let sizes = Dictionary(uniqueKeysWithValues: map.places.indices.filter { map.places[$0].level == level }.map { (map.places[$0].name, MapNames.size(map, $0)) })
        let next = await Task.detached(priority: .userInitiated) {
            map.detail(lo: c.center - reach, hi: c.center + reach, scale: scale, level: level) { sizes[$0.name] ?? .zero }
        }.value
        guard !Task.isCancelled, next != detail else { return }
        withAnimation(reduceMotion || detail == .init() ? nil : .easeOut(duration: 0.2)) { detail = next }
    }

    // MARK: The pointer

    /// The name under a point, or the file: one drawn as a picture is as large as its picture.
    private func under(_ p: CGPoint, in size: CGSize) -> (name: Int?, file: Int?) {
        guard let map, map.positions.count == model.folderProjection.count else { return (nil, nil) }
        let c = camera(map, size), detail = detail.fitting(map), chosen = held(chosen, in: map)
        if chosen == nil, let n = detail.names.first(where: { i in
            let q = c.screen(map.places[i].at, in: size), s = MapNames.size(map, i)
            return abs(q.x - p.x) <= CGFloat(s.x / 2) + 4 && abs(q.y - p.y) <= CGFloat(s.y / 2) + 2
        }) { return (n, nil) }
        if let chosen {
            let ring = MapRing(chosen, neighbors(of: chosen), map, c, size)
            return (nil, ring.file(at: p))
        }
        let near = Self.pictureSide / 2 + 1
        if let r = detail.pictures.first(where: { let q = c.screen(map.positions[Int($0)], in: size); return abs(q.x - p.x) <= near && abs(q.y - p.y) <= near }) { return (nil, Int(r)) }
        let m = c.map(p, in: size), r = Float(9 / c.scale)
        var best: Int?, least = r * r
        map.positions.withUnsafeBufferPointer { b in
            for i in b.indices { let d = b[i] - m, q = d.x * d.x + d.y * d.y; if q < least { least = q; best = i } }
        }
        return (nil, best)
    }
    private func point(at p: CGPoint, in size: CGSize) {
        let u = under(p, in: size)
        if u.file != hovered { hovered = u.file }
        if u.name != hoveredName { hoveredName = u.name }
    }
    private func click(_ p: CGPoint, in size: CGSize) {
        let u = under(p, in: size)
        if let n = u.name { go(to: n, in: size); return }
        if let f = u.file, NSApp.currentEvent?.clickCount == 2 { model.openResult(model.folderProjection[f].path); return }
        withAnimation(.easeOut(duration: 0.16)) { chosen = u.file == chosen ? nil : u.file }
    }
    /// The files nearest to one by meaning, from the graph the layout was made of.
    private func neighbors(of i: Int) -> [Int] {
        let k = model.folderKNNk, all = model.folderKNN, n = min(10, k)
        guard n > 0, i * k + n <= all.count else { return [] }
        return (0 ..< n).map { Int(all[i * k + $0]) }.filter { $0 < model.folderProjection.count }
    }

    /// Smaller where there are many, and growing a little with the map.
    private static func dotRadius(_ n: Int, zoom: CGFloat) -> CGFloat {
        let base: CGFloat = n < 2_000 ? 2.2 : n < 8_000 ? 1.8 : n < 20_000 ? 1.4 : 1
        return base * min(2.2, max(1, pow(zoom, 0.35)))
    }

    // MARK: Controls

    private var caption: some View {
        HStack(spacing: 6) {
            if model.folderProjectionFitting {
                ProgressView().controlSize(.mini)
                Text("Mapping \(folderName)\u{2026}")
            } else {
                Image(systemName: "map").foregroundStyle(.secondary)
                Text(folderName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                let count = model.folderProjection.count, total = model.folderProjectionTotal
                if count > 0 {
                    Text(total > count
                         ? String(localized: "\(count) of \(total) files", comment: "Caption of the folder map: files drawn, of the files in the folder (2 or more)")
                         : String(localized: "\(count) files", comment: "Plural. One: \"1 file\". Caption of the folder map: how many files it draws"))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .glassChip()
    }

    private func zoomControls(_ size: CGSize) -> some View {
        HStack(spacing: 8) {
            if zoom != 1 || center != nil {
                Button { whole() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 22, height: 18).contentShape(Rectangle()) }
                    .help("Whole map  \u{2318}0").accessibilityLabel("Whole map")
                    .padding(.horizontal, 5).padding(.vertical, 5)
                    .glassChip(interactive: true)
                    .transition(.opacity)
            }
            HStack(spacing: 2) {
                Button { step(1 / Self.zoomStep) } label: { Image(systemName: "minus").frame(width: 24, height: 18).contentShape(Rectangle()) }
                    .help("Zoom out  \u{2318}\u{2212}").accessibilityLabel("Zoom out")
                    .keyboardShortcut("-", modifiers: .command).disabled(zoom <= Self.zooms.lowerBound)
                Button { step(Self.zoomStep) } label: { Image(systemName: "plus").frame(width: 24, height: 18).contentShape(Rectangle()) }
                    .help("Zoom in  \u{2318}+").accessibilityLabel("Zoom in")
                    .keyboardShortcut("=", modifiers: .command).disabled(zoom >= Self.zooms.upperBound)
            }
            .padding(.horizontal, 5).padding(.vertical, 5)
            .glassChip(interactive: true)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12, weight: .medium))
        .background { Button { whole() } label: { Text(verbatim: "") }.keyboardShortcut("0", modifiers: .command).opacity(0).accessibilityHidden(true) }
        .opacity(map == nil ? 0 : 1)
    }

    /// `mapview:` in a perf script: zoom:<z>, at:<place name>, file:<end of a path>, hover:<end of a path>, whole.
    private func perf(_ arg: String, in size: CGSize) {
        let p = arg.split(separator: ":", maxSplits: 1).map(String.init)
        func row(_ end: String) -> Int? { model.folderProjection.firstIndex { $0.path.hasSuffix(end) } }
        switch p.first {
        case "zoom": step((Double(p.last ?? "") ?? 1) / zoom)
        case "at": if let i = map?.places.firstIndex(where: { $0.name == p.last }) { go(to: i, in: size) }
        case "file": chosen = row(p.last ?? "")
        case "hover": hovered = row(p.last ?? "")
        case "whole": whole()
        case "spin":   // in and out again over n steps, a frame each: what a step costs the main thread
            let n = Int(p.last ?? "") ?? 120
            Task { @MainActor in
                var gaps: [Double] = []
                for k in 0 ..< n {
                    let t = CACurrentMediaTime()
                    zoom(by: k < n / 2 ? 1.05 : 1 / 1.05, about: CGPoint(x: size.width * 0.6, y: size.height * 0.4), in: size)
                    try? await Task.sleep(for: .milliseconds(6))
                    gaps.append((CACurrentMediaTime() - t) * 1000)
                }
                gaps.sort()
                omniPerfLog(String(format: "mapspin steps=%d step_ms p50=%.1f p90=%.1f max=%.1f pictures=%d", n, gaps[n / 2], gaps[n * 9 / 10], gaps[n - 1], detail.pictures.count))
            }
        default: break
        }
        if let map { omniPerfLog("mapview \(arg) zoom=\(String(format: "%.2f", zoom)) names=\(detail.fitting(map).names.map { map.places[$0].name }.joined(separator: ",")) pictures=\(detail.pictures.count) near=\(detail.near)") }
    }
}

/// The map and everything on it, for one position of the camera. The camera is what SwiftUI animates: a step of an
/// animation is one body, which moves the ground, the names and the pictures by the same amount.
private struct MapCanvas: View, @preconcurrency Animatable {
    let map: FolderMap
    let version: Int
    let files: [ProjectionPoint]
    let detail: FolderMap.Detail
    let hovered: Int?, hoveredName: Int?
    /// The clicked file and the files nearest to it; empty with none.
    let chosen: [Int]
    let ink: MapSurface.Ink
    let dotRadius: CGFloat
    var center: SIMD2<Float>
    var logScale: CGFloat
    let travel: (Int) -> Void

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<Float, Float>> {
        get { AnimatablePair(logScale, AnimatablePair(center.x, center.y)) }
        set { logScale = newValue.first; center = SIMD2(newValue.second.first, newValue.second.second) }
    }

    var body: some View {
        let camera = MapCamera(center: center, scale: pow(2, logScale))
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                MapSurface(map: map, version: version, camera: camera, dotRadius: dotRadius, ink: ink).accessibilityHidden(true)
                Group {
                    ForEach(detail.pictures, id: \.self) { r in
                        if files.indices.contains(Int(r)), map.positions.indices.contains(Int(r)) {
                            MapFile(path: files[Int(r)].path, named: detail.near, lifted: hovered == Int(r))
                                .position(camera.screen(map.positions[Int(r)], in: size))
                                .zIndex(hovered == Int(r) ? 1 : 0)
                                .transition(.opacity.combined(with: .scale(scale: 0.8)))
                        }
                    }
                    ForEach(detail.names, id: \.self) { i in
                        MapPin(map: map, place: i, path: files.indices.contains(Int(map.places[i].picture)) ? files[Int(map.places[i].picture)].path : nil, hovered: hoveredName == i)
                            .position(camera.screen(map.places[i].at, in: size))
                            .transition(.opacity)
                            .accessibilityElement()
                            .accessibilityLabel(Text("\(map.places[i].name.capitalized), \(map.places[i].files) files",
                                                     comment: "Plural. One: \"Invoices, 1 file\". Accessibility label of a named place on the folder map: its name (a word of the model's, in English) and its files"))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { travel(i) }
                    }
                }
                .opacity(chosen.isEmpty ? 1 : 0.12)
                let ring = chosen.first.map { MapRing($0, Array(chosen.dropFirst()), map, camera, size) }
                if let ring { neighborhood(ring).id(ring.file).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: UnitPoint(x: ring.center.x / size.width, y: ring.center.y / size.height)))) }
                if let h = hovered, files.indices.contains(h), !(detail.near && detail.pictures.contains(Int32(h))) {
                    label(h, at: ring?.around.first { $0.file == h }?.at ?? (ring?.file == h ? ring?.center : nil) ?? camera.screen(map.positions[h], in: size), size)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// The clicked file, and the files nearest to it around it.
    private func neighborhood(_ ring: MapRing) -> some View {
        ZStack {
            Canvas { ctx, _ in
                var p = Path()
                for a in ring.around { p.move(to: ring.center); p.addLine(to: a.at) }
                ctx.stroke(p, with: .color(.primary.opacity(0.18)), lineWidth: 1)
            }
            ForEach(ring.around, id: \.file) { a in
                if files.indices.contains(a.file) {
                    MapFile(path: files[a.file].path, named: false, lifted: hovered == a.file, side: MapRing.side).position(a.at)
                }
            }
            if files.indices.contains(ring.file) {
                MapFile(path: files[ring.file].path, named: true, lifted: hovered == ring.file, side: MapRing.middle).position(ring.center)
            }
        }
    }

    /// The file under the pointer: its picture and name over it, or under it at the top of the pane.
    private func label(_ i: Int, at: CGPoint, _ size: CGSize) -> some View {
        let below = at.y < 150
        return ZStack {
            if !detail.pictures.contains(Int32(i)), !chosen.contains(i) {
                Circle().strokeBorder(.primary, lineWidth: 1.5).frame(width: dotRadius * 2 + 7, height: dotRadius * 2 + 7).position(at)
            }
            VStack(spacing: 6) {
                Thumbnail(path: files[i].path, side: 96)
                Text((files[i].path as NSString).lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
            }
            .padding(8)
            .glassPanel(cornerRadius: 14)
            .position(x: min(max(at.x, 92), max(92, size.width - 92)), y: below ? at.y + 88 : at.y - 88)
        }
    }
}

/// THE FILES NEAREST TO ONE, AROUND IT. By meaning they are the nearest there are, so on the map they lie on top of each
/// other and of it: each is drawn a step out, on the side it lies on.
struct MapRing {
    static let middle: CGFloat = 68, side: CGFloat = 46
    private static let radius: CGFloat = 104

    let file: Int
    let center: CGPoint
    let around: [(file: Int, at: CGPoint)]

    init(_ one: Int, _ others: [Int], _ map: FolderMap, _ camera: MapCamera, _ size: CGSize) {
        file = one
        let r = Self.radius, reach = r + Self.side / 2 + 12, here = camera.screen(map.positions[one], in: size)
        // Whole in the pane, or in the middle of one too small for it.
        func held(_ v: CGFloat, _ length: CGFloat) -> CGFloat { length < 2 * reach ? length / 2 : min(max(v, reach), length - reach) }
        let middle = CGPoint(x: held(here.x, size.width), y: held(here.y, size.height))
        center = middle
        var by: [(Int, Float)] = []
        for i in others where map.positions.indices.contains(i) {
            let d = map.positions[i] - map.positions[one]
            by.append((i, atan2(d.y, d.x)))
        }
        by.sort { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
        let first = Double(by.first?.1 ?? 0), step = 2 * Double.pi / Double(max(1, by.count))
        around = by.indices.map { (k: Int) -> (file: Int, at: CGPoint) in
            let a = first + step * Double(k)
            return (by[k].0, CGPoint(x: middle.x + r * CGFloat(cos(a)), y: middle.y + r * CGFloat(sin(a))))
        }
    }

    func file(at p: CGPoint) -> Int? {
        if abs(p.x - center.x) <= Self.middle / 2, abs(p.y - center.y) <= Self.middle / 2 { return file }
        return around.first { abs($0.at.x - p.x) <= Self.side / 2 + 2 && abs($0.at.y - p.y) <= Self.side / 2 + 2 }?.file
    }
}

/// A file on the map: its picture as a print, and near enough its name under it.
private struct MapFile: View {
    let path: String
    let named: Bool
    let lifted: Bool
    var side = FolderMapView.pictureSide

    var body: some View {
        let picture = Thumbnail.isPicture(path)
        Thumbnail(path: path, side: side, corner: 7)
            .overlay { if picture { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 1.5) } }
            .shadow(color: .black.opacity(picture ? (lifted ? 0.30 : 0.20) : 0), radius: lifted ? 6 : 2.5, y: lifted ? 3 : 1)
            .scaleEffect(lifted ? 1.12 : 1)
            .animation(.easeOut(duration: 0.12), value: lifted)
            .overlay(alignment: .bottom) {
                if named {
                    Text((path as NSString).lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                        .frame(width: 92).offset(y: 17).mapHalo()
                }
            }
    }
}

/// The names' type: larger for a place with more files, three quarters of the way down for the smallest.
enum MapNames {
    static func font(_ m: FolderMap, _ i: Int) -> CGFloat {
        let p = m.places[i], most = m.places.first { $0.level == p.level }?.files ?? 1
        return (p.level == 0 ? 14 : 13) + (p.level == 0 ? 8 : 4) * CGFloat(p.files) .squareRoot() / CGFloat(max(1, most)).squareRoot()
    }
    /// The place's picture (`side`, 0 with none) over its name.
    static func size(_ m: FolderMap, _ i: Int) -> SIMD2<Float> {
        let s = (m.places[i].name.capitalized as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: font(m, i), weight: .semibold)])
        let side = side(m, i)
        return SIMD2(Float(max(s.width, side)), Float(s.height + (side > 0 ? side + gap : 0)))
    }
    static let gap: CGFloat = 4
    static func side(_ m: FolderMap, _ i: Int) -> CGFloat { m.places[i].picture < 0 ? 0 : (36 + font(m, i)).rounded() }
}

/// A place: the file that is most what it is about, and its name under it.
private struct MapPin: View {
    let map: FolderMap
    let place: Int
    let path: String?
    let hovered: Bool
    var body: some View {
        VStack(spacing: MapNames.gap) {
            if let path { MapFile(path: path, named: false, lifted: hovered, side: MapNames.side(map, place)) }
            Text(map.places[place].name.capitalized)
                .font(.system(size: MapNames.font(map, place), weight: .semibold))
                .foregroundStyle(hovered ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .fixedSize()
                .mapHalo()
        }
    }
}

private extension View {
    /// Type over dots and pictures, set off from them by the pane's own color, as a map sets its names.
    func mapHalo() -> some View {
        let c = Color(nsColor: .windowBackgroundColor)
        return shadow(color: c, radius: 1).shadow(color: c, radius: 1.5).shadow(color: c.opacity(0.8), radius: 3)
    }
}

/// Scroll wheel and two-finger scroll over the map, as a zoom about the pointer. SwiftUI hands a view neither, so a
/// local monitor does, held to the map's frame: anywhere else still scrolls.
final class ScrollZoomCatcher {
    var onScroll: ((_ location: CGPoint, _ factor: CGFloat, _ size: CGSize) -> Void)?
    var vizFrame: CGRect = .zero          // in SwiftUI's global coordinates
    weak var window: NSWindow?            // the window it is in: coordinates alone also match Settings or Quick Look above it
    private var monitor: Any?

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window, let content = event.window?.contentView else { return event }
            let p = event.locationInWindow
            let sp = CGPoint(x: p.x, y: content.bounds.height - p.y)   // AppKit (bottom-left) -> SwiftUI (top-left)
            guard self.vizFrame.contains(sp) else { return event }
            // A trackpad's deltas are large and continuous, a wheel's notches small and discrete.
            let d = Double(event.scrollingDeltaY), factor = CGFloat(event.hasPreciseScrollingDeltas ? exp(d * 0.004) : exp(d * 0.12))
            if abs(factor - 1) > 1e-4 { self.onScroll?(CGPoint(x: sp.x - self.vizFrame.minX, y: sp.y - self.vizFrame.minY), factor, self.vizFrame.size) }
            return nil
        }
    }
    func remove() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil; onScroll = nil }
    deinit { remove() }
}

/// Tells the scroll monitor which window the map is in.
private struct MapWindowProbe: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Probe: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); found?(window) }
    }
    func makeNSView(context: Context) -> Probe { let p = Probe(); p.found = found; return p }
    func updateNSView(_ view: Probe, context: Context) {}
}

extension Notification.Name {
    static let omniPerfMap = Notification.Name("omni.perf.map")
}
