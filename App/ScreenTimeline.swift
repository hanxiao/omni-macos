import SwiftUI
import AppKit
import CoreVideo
import QuartzCore
import OmniKit

/// One day of a screen history on one display, as the timeline lists it: this Mac's, or a linked Mac's as
/// that Mac read it (LinkResponder.shots).
struct ShotListing: Sendable {
    /// The local days that have shots, oldest first.
    var days: [Date] = []
    var day: Date?
    /// The displays that have shots in `day`, and the one listed.
    var displays: [UInt32] = []
    var display: UInt32?
    var shots: [ScreenHistory.Shot] = []

    /// BLOCKING: reads the segments' tables. No day: the newest. No display: the one with the most shots.
    static func read(_ history: ScreenHistory, day: Date?, display: UInt32?, calendar: Calendar = .current) -> ShotListing {
        var out = ShotListing()
        out.days = history.days(calendar: calendar)
        // A day that is gone (deleted, or past retention) gives way to the one after it.
        out.day = day.flatMap { d in out.days.contains(d) ? d : out.days.first { $0 > d } } ?? out.days.last
        guard let d = out.day, let next = calendar.date(byAdding: .day, value: 1, to: d) else { return out }
        let all = history.shots(from: d.timeIntervalSince1970, to: next.timeIntervalSince1970 - 0.001)
        var counts: [UInt32: Int] = [:]
        for s in all { counts[s.display, default: 0] += 1 }
        out.displays = counts.keys.sorted()
        out.display = display.flatMap { counts[$0] == nil ? nil : $0 }
            ?? counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
        out.shots = all.filter { $0.display == out.display }
        return out
    }
}

/// What the Screenshots place shows: one day of the screen history as points on a track, and the
/// shot under the playhead.
///
/// ITS OWN OBJECT, NOT AppModel's. Dragging the playhead moves `selected` once per pointer event;
/// in AppModel that would re-run whatever else reads the model in the same body. Only the
/// timeline's own views read this. The picture is not observed state at all: a decoded shot goes
/// straight into a layer (`ShotSurfaceView`), so a drag draws frames without a SwiftUI render.
@MainActor @Observable
final class ScreenTimelineState {
    /// The one on screen, for the perf script's steps.
    @ObservationIgnored static weak var current: ScreenTimelineState?

    /// The local days that have shots, oldest first.
    private(set) var days: [Date] = []
    private(set) var day: Date?
    /// The displays that have shots in `day`, and the one shown.
    private(set) var displays: [UInt32] = []
    private(set) var display: UInt32?
    /// The day's shots on `display`, oldest first.
    private(set) var shots: [ScreenHistory.Shot] = []
    private(set) var selected: Int?
    /// The shown shot's pixel size, for the frame it sits in.
    private(set) var pixelSize = CGSize(width: 16, height: 10)
    /// False until the first listing: the empty state is not shown over a history not read yet.
    private(set) var loaded = false
    /// The part of the shown shot that is selected, in shares of its width and height from its top left.
    private(set) var region: CGRect?
    /// The stretch of the day the track shows when it is zoomed in; nil is the whole day.
    private(set) var window: ClosedRange<Double>?

    /// Whose history it is: this Mac's, or a linked Mac's, asked over the link and looked at only.
    enum Source: Sendable { case here(ScreenHistory), linked(String, LinkServed) }
    @ObservationIgnored private let source: Source
    var linked: Bool { if case .linked = source { true } else { false } }
    private var history: ScreenHistory? { if case .here(let h) = source { h } else { nil } }
    /// Why a linked Mac's history could not be read, while there is nothing to show.
    private(set) var failure: String?
    /// The shot asked for has been on its way from a linked Mac long enough to say so.
    private(set) var waiting = false
    /// A linked Mac's pictures as they came, so a step back does not cross the network again.
    @ObservationIgnored private let received = ReceivedShots()
    @ObservationIgnored private weak var surface: ShotSurfaceView?
    /// Held while it is on screen, so the decoder's pool does not hand its surface out again.
    /// By id AND time: after a delete rewrites a segment, the same id is another shot.
    @ObservationIgnored private var shown: (id: String, time: Double, pixels: CVPixelBuffer)?
    @ObservationIgnored private var wanted: ScreenHistory.Shot?
    @ObservationIgnored private var decoding = false
    @ObservationIgnored private var generation = 0
    /// Decode times since the last `takeDecodeTimes`, in ms (the `shotscrub` step).
    @ObservationIgnored private var decodeTimes: [Double] = []

    /// Listings and decodes, one at a time and off the main thread.
    private nonisolated static let queue = DispatchQueue(label: "omni.screen.timeline", qos: .userInitiated)

    init(_ source: Source) {
        self.source = source
        Self.current = self
    }

    var shot: ScreenHistory.Shot? { selected.flatMap { shots.indices.contains($0) ? shots[$0] : nil } }

    // MARK: The track's span

    /// The day on the track: first shot to last, never under ten minutes.
    var daySpan: ClosedRange<Double> {
        guard let first = shots.first?.time, let last = shots.last?.time else { return 0 ... 1 }
        let pad = max(0, 600 - (last - first)) / 2
        return (first - pad) ... (last + pad)
    }

    /// What the track covers now.
    var span: ClosedRange<Double> { window ?? daySpan }

    /// The closest the track zooms: two minutes across, a shot every 5 s well apart.
    static let shortestWindow = 120.0

    /// Zoom by `factor` (over 1: in), the moment at `fraction` of the track's width staying under
    /// the pointer.
    func zoom(by factor: Double, around fraction: Double) {
        let day = daySpan, now = span
        let dayLength = day.upperBound - day.lowerBound, length = now.upperBound - now.lowerBound
        let next = min(dayLength, max(min(Self.shortestWindow, dayLength), length / factor))
        guard abs(next - length) > 0.001 else { return }
        if next >= dayLength { showWholeDay(); return }
        setWindow(start: now.lowerBound + fraction * (length - next), length: next)
    }

    /// Zoom about the playhead, or the middle when it is off the track.
    func zoomAboutSelection(by factor: Double) {
        let now = span
        let f = shot.flatMap { now.contains($0.time) ? ($0.time - now.lowerBound) / (now.upperBound - now.lowerBound) : nil } ?? 0.5
        zoom(by: factor, around: f)
    }

    /// Move a zoomed track along the day by a fraction of its width.
    func pan(by fraction: Double) {
        guard let w = window else { return }
        let length = w.upperBound - w.lowerBound
        setWindow(start: w.lowerBound + fraction * length, length: length)
    }

    func showWholeDay() { if window != nil { window = nil } }

    private func setWindow(start: Double, length: Double) {
        let day = daySpan
        guard length < day.upperBound - day.lowerBound else { showWholeDay(); return }
        let lo = min(max(start, day.lowerBound), day.upperBound - length)
        let next = lo ... (lo + length)
        if window != next { window = next }
    }

    /// A zoomed track follows the playhead when a key or a new shot moves it off either end.
    private func reveal(_ time: Double) {
        guard let w = window, !w.contains(time) else { return }
        let length = w.upperBound - w.lowerBound
        setWindow(start: time - length * (time < w.lowerBound ? 0.1 : 0.9), length: length)
    }

    /// The first shot at or after a moment; `shots.count` when there is none.
    private func firstIndex(atOrAfter time: Double) -> Int {
        var lo = 0, hi = shots.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if shots[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: Listing

    /// Read the history again. The day and the shot stay where they are while they still exist; a
    /// timeline standing on the newest shot follows the next one in.
    func reload(day requested: Date? = nil, display requestedDisplay: UInt32? = nil) {
        generation += 1
        let generation = generation
        let wantDay = requested ?? day
        let wantDisplay = requestedDisplay ?? display
        let follows = requested == nil && requestedDisplay == nil && day == days.last
            && (selected == nil || selected == shots.count - 1)
        // Another display opens at the moment the playhead is on.
        let keep = requested == nil ? shot : nil
        Self.list(source, day: follows ? nil : wantDay, display: wantDisplay) { [weak self] listing, _, failure in
            guard let self, self.generation == generation else { return }
            self.apply(listing, keep: follows ? nil : keep?.time, failure: failure)
        }
    }

    /// A linked Mac says nothing when it takes a shot: its timeline, at the newest one, looks for the next.
    func lookForNewer() { if linked, day == days.last, selected == nil || selected == shots.count - 1 { reload() } }

    /// Open at a shot: its day, its display, the playhead on it.
    func go(to target: ScreenHistory.Shot) {
        generation += 1
        let generation = generation
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: target.time))
        Self.list(source, day: day, display: target.display) { [weak self] listing, _, failure in
            guard let self, self.generation == generation else { return }
            self.apply(listing, keep: target.time, failure: failure)
        }
    }

    /// The same on a linked Mac's timeline, by the shot's path there: that Mac knows its day and display.
    func go(toPath path: String) {
        generation += 1
        let generation = generation
        Self.list(source, day: nil, display: nil, path: path) { [weak self] listing, at, failure in
            guard let self, self.generation == generation else { return }
            self.apply(listing, keep: at, failure: failure)
        }
    }

    /// `done`: the listing, when the shot at `path` was taken, and why there is none.
    private nonisolated static func list(_ source: Source, day: Date?, display: UInt32?, path: String? = nil,
                                         done: @escaping @MainActor @Sendable (ShotListing?, Double?, String?) -> Void) {
        switch source {
        case .here(let history):
            queue.async {
                let listing = ShotListing.read(history, day: day, display: display)
                DispatchQueue.main.async { MainActor.assumeIsolated { done(listing, nil, nil) } }
            }
        case .linked(let peer, let link):
            Task.detached(priority: .userInitiated) {
                do {
                    let found = try await link.shots(peer, day: day, display: display, path: path)
                    await done(found.listing, found.at, nil)
                } catch {
                    await done(nil, nil, LinkController.describe(error))
                }
            }
        }
    }

    /// No listing: what is on screen stays, and with nothing there the reason is shown.
    private func apply(_ listing: ShotListing?, keep: Double?, failure why: String?) {
        let reason = loaded ? nil : why
        if failure != reason { failure = reason }
        guard let listing else { return }
        if days != listing.days { days = listing.days }
        if day != listing.day || display != listing.display { showWholeDay() }
        if day != listing.day { day = listing.day }
        if displays != listing.displays { displays = listing.displays }
        if display != listing.display { display = listing.display }
        if shots != listing.shots { shots = listing.shots }
        if !loaded { loaded = true }
        if let w = window { setWindow(start: w.lowerBound, length: w.upperBound - w.lowerBound) }
        // The shot kept is found by its time: a delete renumbers the shots after it in their
        // segment. One that is gone leaves the playhead on its nearest neighbour.
        var index = shots.isEmpty ? nil : shots.count - 1
        if let keep, !shots.isEmpty {
            var i = min(firstIndex(atOrAfter: keep), shots.count - 1)
            if i > 0, keep - shots[i - 1].time < shots[i].time - keep { i -= 1 }
            index = i
        }
        if selected != index { selected = index }
        if let shot { reveal(shot.time); show(shot) } else { clearPicture() }
    }

    // MARK: Moving

    func select(_ index: Int) {
        guard shots.indices.contains(index), index != selected else { return }
        selected = index
        reveal(shots[index].time)
        show(shots[index])
    }

    /// The shot nearest a moment, among those on the track: a drag never leaves what it shows.
    func select(nearest time: Double) {
        let on = span
        let lo = firstIndex(atOrAfter: on.lowerBound), hi = firstIndex(atOrAfter: on.upperBound.nextUp) - 1
        guard lo <= hi else { return }
        var i = min(max(firstIndex(atOrAfter: time), lo), hi)
        if i > lo, time - shots[i - 1].time <= shots[i].time - time { i -= 1 }
        select(i)
    }

    func step(_ by: Int) {
        guard let selected else { return }
        select(min(max(selected + by, 0), shots.count - 1))
    }

    /// To the next shot the index holds, in either direction.
    func stepIndexed(forward: Bool) {
        guard let selected else { return }
        var i = selected + (forward ? 1 : -1)
        while shots.indices.contains(i) {
            if shots[i].indexed { select(i); return }
            i += forward ? 1 : -1
        }
    }

    func selectEnd(last: Bool) {
        guard !shots.isEmpty else { return }
        select(last ? shots.count - 1 : 0)
    }

    func stepDay(_ by: Int) {
        guard let day, let i = days.firstIndex(of: day), days.indices.contains(i + by) else { return }
        reload(day: days[i + by])
    }

    // MARK: The picture

    func attach(_ view: ShotSurfaceView) {
        surface = view
        view.show(shown?.pixels, time: shown?.time ?? 0)
    }

    /// LATEST WINS. A drag asks for a shot per pointer event and a decode takes a few ms: one
    /// decode runs at a time, and when it lands the newest request is the next one, never a queue
    /// of shots the playhead already left.
    private func show(_ shot: ScreenHistory.Shot) {
        wanted = shot
        if !decoding { decodeNext() }
    }

    private func decodeNext() {
        guard let shot = wanted else { return }
        wanted = nil
        guard shown?.id != shot.id || shown?.time != shot.time else { return }
        decoding = true
        let slow = linked ? Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled, let self, !self.waiting { self.waiting = true }
        } : nil
        Self.decode(shot, from: source, received) { [weak self] box, ms in
            slow?.cancel()
            guard let self else { return }
            if self.waiting { self.waiting = false }
            self.decoding = false
            self.decodeTimes.append(ms)
            // Another shot's picture under this one's time says something was on screen that was not.
            if box.pixels == nil, self.linked, self.wanted == nil { self.shown = nil; self.select(region: nil); self.surface?.show(nil, time: 0) }
            if let pixels = box.pixels, !self.shots.isEmpty {
                self.shown = (shot.id, shot.time, pixels)
                self.select(region: nil)   // it was a part of the shot before
                let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
                if size != self.pixelSize { self.pixelSize = size }
                self.surface?.show(pixels, time: shot.time)
            }
            self.decodeNext()
        }
    }

    private func clearPicture() {
        wanted = nil
        shown = nil
        select(region: nil)
        surface?.show(nil, time: 0)
    }

    private struct PixelBox: @unchecked Sendable { let pixels: CVPixelBuffer? }

    /// A linked Mac's pictures, up to 64 MB of them.
    private final class ReceivedShots: @unchecked Sendable {
        private let cache = NSCache<NSString, NSData>()
        init() { cache.totalCostLimit = 64 << 20 }
        private func key(_ s: ScreenHistory.Shot) -> NSString { "\(s.id) \(s.time)" as NSString }
        subscript(_ s: ScreenHistory.Shot) -> Data? { cache.object(forKey: key(s)) as Data? }
        func keep(_ d: Data, _ s: ScreenHistory.Shot) { cache.setObject(d as NSData, forKey: key(s), cost: d.count) }
    }

    private nonisolated static func decode(_ shot: ScreenHistory.Shot, from source: Source, _ received: ReceivedShots,
                                           done: @escaping @MainActor @Sendable (PixelBox, Double) -> Void) {
        let t0 = CACurrentMediaTime()
        @Sendable func finish(_ pixels: @escaping @Sendable () -> CVPixelBuffer?) {
            queue.async {
                let box = PixelBox(pixels: pixels())
                let ms = (CACurrentMediaTime() - t0) * 1000
                DispatchQueue.main.async { MainActor.assumeIsolated { done(box, ms) } }
            }
        }
        switch source {
        case .here(let history): finish { history.pixels(shot) }
        case .linked(let peer, let link):
            Task.detached(priority: .userInitiated) {
                var data = received[shot]
                if data == nil, let sent = try? await link.shot(peer, shot) { received.keep(sent, shot); data = sent }
                let jpeg = data
                finish {
                    jpeg.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                        .flatMap(ScreenCodec.pixels)
                }
            }
        }
    }

    func select(region r: CGRect?) {
        guard r != region else { return }
        region = r
        surface?.mark(r)
    }

    /// The shown shot, or the part of it selected, as a picture file. The same one as long as the same is
    /// shown: a menu asks for it as it opens and again as an item of it is chosen.
    func picture() -> ShotDragFile? {
        guard let shown else { return nil }
        if let file, file.time == shown.time, file.region == region, file.id == shown.id { return file }
        let made = ShotDragFile(shown.pixels, id: shown.id, time: shown.time, region: region)
        file = made
        return made
    }
    @ObservationIgnored private var file: ShotDragFile?

    /// What is shown (the part selected, or all of it) onto the pasteboard, as a picture. Written off the main
    /// thread: a full frame is 75 ms of encoding at 1920 x 1080 and more on a larger display.
    func copyPicture() {
        guard let file = picture() else { return }
        Self.queue.async {
            guard let url = file.wait(), let png = try? Data(contentsOf: url) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { OmniPasteboard.copyImage(png: png) } }
        }
    }

    /// Where the index holds the shown shot, when it does. A linked Mac's goes as the picture it came as.
    func pathOfShown() -> String? { shot.flatMap { history?.path(of: $0) } }

    // MARK: Deleting

    enum DeleteScope: String, Sendable { case shot, session, day }

    /// What a delete would remove: the span, the display (nil: every display), and how many shots.
    struct Deletion: Sendable {
        let scope: DeleteScope
        let from: Double, to: Double
        let display: UInt32?
        let shots: Int
    }

    /// The span a delete around the selected shot covers. One shot is that shot on its display; a
    /// session (the stretch of work around it, shots no more than five minutes apart) and a day
    /// go on every display: what was on the other screen then is part of the same work.
    func deletion(_ scope: DeleteScope, done: @escaping @MainActor @Sendable (Deletion?) -> Void) {
        guard let shot, let day, let history else { done(nil); return }
        if scope == .shot { done(Deletion(scope: scope, from: shot.time, to: shot.time, display: shot.display, shots: 1)); return }
        Self.queue.async {
            var found: Deletion?
            if scope == .session, let s = history.session(around: shot.time) {
                found = Deletion(scope: scope, from: s.start, to: s.end, display: nil, shots: s.shots)
            } else if scope == .day, let next = Calendar.current.date(byAdding: .day, value: 1, to: day) {
                let from = day.timeIntervalSince1970, to = next.timeIntervalSince1970 - 0.001
                found = Deletion(scope: scope, from: from, to: to, display: nil, shots: history.shots(from: from, to: to).count)
            }
            let out = found
            DispatchQueue.main.async { MainActor.assumeIsolated { done(out) } }
        }
    }

    // MARK: The perf script

    var perfSummary: [String: Any] {
        ["day": day.map { $0.timeIntervalSince1970 } ?? 0, "days": days.count, "shots": shots.count,
         "display": display ?? 0, "displays": displays.count,
         "window": window.map { [$0.lowerBound, $0.upperBound] } ?? [],
         "indexed": shots.reduce(0) { $0 + ($1.indexed ? 1 : 0) }, "selected": selected ?? -1,
         "shown": shown?.id ?? "", "time": shot?.time ?? 0, "app": shot?.app ?? "", "title": shot?.title ?? ""]
    }

    /// `shotpress:<left|right|option|slow>|x,y[|x,y]` in shares of the shot: the button down, along to the second point
    /// and up, as events through the window; the menu that opens is logged and closed. `slow` is the left button at a
    /// hand's pace, an event a turn of the run loop: the window resets the cursor rectangles between them, as it does
    /// under a real pointer, and a drag begins narrow whatever it ends as (issue #36).
    func perfPress(_ arg: String) {
        guard let surface, let window = surface.window else { return }
        let p = arg.split(separator: "|").map(String.init)
        let at = p.dropFirst().map { t -> NSPoint in
            let v = t.split(separator: ",").compactMap { Double($0) }
            return surface.convert(NSPoint(x: (v.first ?? 0) * surface.bounds.width, y: (v.last ?? 0) * surface.bounds.height), to: nil)
        }
        guard let from = at.first else { return }
        let right = p.first == "right", flags: NSEvent.ModifierFlags = p.first == "option" ? .option : []
        let opened = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let object = note.object   // posted on the main thread, where this runs
            MainActor.assumeIsolated {
                guard let menu = object as? NSMenu else { return }
                omniPerfLog("shot-press menu opened items=\(menu.items.map { $0.isSeparatorItem ? "-" : $0.title }.joined(separator: "|"))")
                menu.perform(#selector(NSMenu.cancelTracking), with: nil, afterDelay: 0.3, inModes: [.eventTracking, .common])
            }
        }
        func send(_ type: NSEvent.EventType, _ q: NSPoint) {
            guard let e = NSEvent.mouseEvent(with: type, location: q, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            window.sendEvent(e)
        }
        let to = at.dropFirst().first
        func along(_ k: Int, of n: Int) -> NSPoint {
            NSPoint(x: from.x + ((to ?? from).x - from.x) * CGFloat(k) / CGFloat(n), y: from.y + ((to ?? from).y - from.y) * CGFloat(k) / CGFloat(n))
        }
        func up() {
            send(right ? .rightMouseUp : .leftMouseUp, to ?? from)
            NotificationCenter.default.removeObserver(opened)
            omniPerfLog("shot-press \(arg) region=\(region.map { String(format: "%.2f,%.2f %.2fx%.2f", $0.minX, $0.minY, $0.width, $0.height) } ?? "none")")
        }
        send(right ? .rightMouseDown : .leftMouseDown, from)
        guard p.first == "slow", to != nil else {
            if to != nil { for k in 1 ... 8 { send(.leftMouseDragged, along(k, of: 8)) } }
            return up()
        }
        Task { @MainActor in
            for k in 1 ... 40 {
                send(.leftMouseDragged, along(k, of: 40))
                // A key window does this by itself between the events of a real drag. Here as well, so that the probe
                // fires whether or not the test's window is the key one.
                window.resetCursorRects()
                try? await Task.sleep(for: .milliseconds(25))
            }
            up()
        }
    }

    /// `shotmenu`: what the menu over the shot has in it now, and the file it acts on.
    func perfMenu() {
        let names = surface?.pictureMenu()?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
        omniPerfLog("shot-menu region=\(region.map { "\($0)" } ?? "none") items=\(names.joined(separator: "|"))")
        let file = picture()
        DispatchQueue.global(qos: .userInitiated).async {
            let url = file?.wait(), size = url.flatMap { NSImageRep(contentsOf: $0) }.map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? ""
            omniPerfLog("shot-picture \(size) \(url?.lastPathComponent ?? "none")")
        }
    }

    /// `shotdragfile`: write the file a drag of the shown shot would carry, and log what it cost.
    func perfDragFile() {
        guard let shown else { omniPerfLog("shot-dragfile nothing shown"); return }
        let t0 = CACurrentMediaTime()
        let file = ShotDragFile(shown.pixels, id: shown.id, time: shown.time, region: region)
        DispatchQueue.global(qos: .userInitiated).async {
            let url = file.wait()
            let bytes = url.flatMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize } ?? 0
            omniPerfLog(String(format: "shot-dragfile ms=%.0f bytes=%d path=%@", (CACurrentMediaTime() - t0) * 1000, bytes, url?.path ?? ""))
        }
    }

    /// `shotscrub`: walk `count` shots back from the newest and forward again, each asked for as
    /// the one before lands, and log what a decode cost.
    func perfScrub(_ count: Int, done: @escaping @MainActor () -> Void) {
        guard !shots.isEmpty else { done(); return }
        decodeTimes = []
        let n = min(count, shots.count - 1)
        let path = (0 ... n).map { shots.count - 1 - $0 } + (0 ..< n).reversed().map { shots.count - 1 - $0 }
            + stride(from: shots.count - 1, through: 0, by: -max(1, shots.count / 40)).map { $0 }
        Task { @MainActor in
            let t0 = CACurrentMediaTime()
            for i in path {
                select(i)
                while decoding || wanted != nil { try? await Task.sleep(nanoseconds: 500_000) }
            }
            let times = decodeTimes.sorted()
            if !times.isEmpty {
                omniPerfLog(String(format: "shotscrub steps=%d decodes=%d p50_ms=%.1f p90_ms=%.1f max_ms=%.1f wall_ms=%.0f",
                                   path.count, times.count, times[times.count / 2], times[times.count * 9 / 10],
                                   times[times.count - 1], (CACurrentMediaTime() - t0) * 1000))
            }
            done()
        }
    }
}

/// A shot as a file, or the part of one that is selected: a PNG named as macOS names a screenshot, in a temporary
/// folder of Omni's. What a drag carries, and what the menu's items act on.
///
/// A REAL FILE, NOT A PROMISE. A promised file is written when it is dropped, and only where the
/// receiver asks for one: the Finder, Mail and Notes do, a Dock icon, a browser's upload area and
/// most chat windows take a file that already exists. So the file is written when the button goes
/// down on the shot, off the main thread, and a drag that starts before it is done waits for it.
final class ShotDragFile: @unchecked Sendable {
    private static let folder = AppModel.shotDragDirectory
    let id: String, time: Double, region: CGRect?
    private let group = DispatchGroup()
    /// Written before the group is left, read after a wait on it.
    private var url: URL?

    private struct Pixels: @unchecked Sendable { let buffer: CVPixelBuffer }

    init(_ pixels: CVPixelBuffer, id: String, time: Double, region: CGRect? = nil) {
        (self.id, self.time, self.region) = (id, time, region)
        let held = Pixels(buffer: pixels)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            url = Self.write(held.buffer, time: time, region: region)
            group.leave()
        }
    }

    func wait() -> URL? {
        group.wait()
        return url
    }

    /// The file once it is written, off the main actor.
    func ready() async -> URL? {
        await withCheckedContinuation { c in group.notify(queue: .global(qos: .userInitiated)) { c.resume(returning: self.url) } }
    }

    private static let namePrefix = "Screenshot ", nameSuffix = ".png"
    /// "2026-12-23 at 21.20.56": what the name of a part has after it is not the time.
    private static let stampLength = 22

    /// How a file here spells its shot's second, in the Mac's time zone.
    private static func nameFormat() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }

    /// A SHOT THAT WAS DELETED IS NOT LEFT HERE AS A PICTURE. A shot dragged out of the timeline is
    /// written here and stayed until the next drag a day on, whatever became of the shot: deleted,
    /// cleared or past the days kept, it was still a PNG in the temporary folder. The files of
    /// the shots in these spans go with them, on every display (a name says the second, not the
    /// display, and what is taken too is written again at the next drag). So do the parts of them searched by,
    /// which are kept as every picture searched by is, less those a bookmark names (`queries`, a folder each).
    /// BLOCKING: lists the folders.
    nonisolated static func forget(_ spans: [(from: Double, to: Double)], queries: [URL]) {
        let fm = FileManager.default
        guard !spans.isEmpty else { return }
        let f = nameFormat()
        let parts = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter(\.hasDirectoryPath)
        for dir in [folder] + parts + queries {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(namePrefix) && name.hasSuffix(nameSuffix) {
                guard let second = f.date(from: String(name.dropFirst(namePrefix.count).prefix(stampLength)))?.timeIntervalSince1970 else { continue }
                // A name's second is the shot's, or the one after it for a shot in its last half millisecond.
                if spans.contains(where: { second >= $0.from.rounded(.down) - 1 && second <= $0.to.rounded(.down) + 1 }) {
                    try? fm.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
    }

    /// The pixels of a part of a shot that is `width` by `height`: whole ones, and never none.
    static func pixels(of region: CGRect, width: Int, height: Int) -> CGRect {
        let w = CGFloat(width), h = CGFloat(height)
        let x = min(max(0, (region.minX * w).rounded()), w - 1), y = min(max(0, (region.minY * h).rounded()), h - 1)
        return CGRect(x: x, y: y, width: max(1, min(w, (region.maxX * w).rounded()) - x), height: max(1, min(h, (region.maxY * h).rounded()) - y))
    }

    private static func write(_ pixels: CVPixelBuffer, time: Double, region: CGRect?) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // A day keeps a file past any drop that still reads it.
        let old = Date().addingTimeInterval(-86_400)
        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date < old {
                try? fm.removeItem(at: file)
            }
        }
        guard var image = ScreenCodec.cgImage(pixels) else { return nil }
        var dir = folder, name = namePrefix + nameFormat().string(from: Date(timeIntervalSince1970: time))
        if let region {
            let part = Self.pixels(of: region, width: image.width, height: image.height)
            guard let cut = image.cropping(to: part) else { return nil }
            image = cut
            name += " crop"
            // A folder for each part, so that two of one shot are two files.
            dir = folder.appendingPathComponent("\(Int(part.minX))-\(Int(part.minY))-\(Int(part.width))-\(Int(part.height))", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let url = dir.appendingPathComponent(name + nameSuffix)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }
}

/// The decoded shot, drawn by a layer straight from the decoder's surface: no copy and no image
/// conversion per frame.
///
/// A PART OF IT IS SELECTED AS IN PREVIEW: dragged over, moved by its edges and corners, let go with a click beside
/// it or Escape; Select All takes the whole shot. The selection is a picture of its own: its menu opens as it is
/// made, and dragged it leaves as a file. The whole shot is dragged out with Option held, or from Select All.
final class ShotSurfaceView: NSView, NSDraggingSource {
    /// Set by the timeline: the part selected (nil: none), its file or the shot's, its menu, and Copy.
    var selected: (CGRect?) -> Void = { _ in }
    var picture: () -> ShotDragFile? = { nil }
    var pictureMenu: () -> NSMenu? = { nil }
    var copyPicture: () -> Void = {}

    private let shot = CALayer(), dim = CAShapeLayer(), edge = CAShapeLayer()
    private var pixels: CVPixelBuffer?
    private var region: CGRect?
    /// What a press began: the shot or its part leaving as a file, a new part from a corner, or an edge moved.
    private enum Press { case carry(NSPoint, ShotDragFile), mark(from: CGPoint, moved: Bool), edge(CGRect, x: Int, y: Int) }
    private var press: Press?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shot.contentsGravity = .resizeAspect
        shot.minificationFilter = .trilinear
        dim.fillRule = .evenOdd
        dim.fillColor = CGColor(gray: 0, alpha: 0.38)
        edge.fillColor = nil
        edge.strokeColor = CGColor(gray: 1, alpha: 1)
        edge.lineWidth = 1.5
        edge.shadowColor = CGColor(gray: 0, alpha: 1); edge.shadowOpacity = 0.35; edge.shadowRadius = 1.5; edge.shadowOffset = .zero
        for l in [shot, dim, edge] {
            l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "hidden": NSNull()]
            layer?.addSublayer(l)
        }
        mark(nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    override func layout() {
        super.layout()
        for l in [shot, dim, edge] { l.frame = bounds }
        outline(region)
    }

    func show(_ pixels: CVPixelBuffer?, time: Double) {
        self.pixels = pixels
        guard let pixels else { shot.contents = nil; return }
        if let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() {
            shot.contents = surface
        } else {
            shot.contents = ScreenCodec.cgImage(pixels)
        }
    }

    // MARK: The part selected

    func mark(_ r: CGRect?) {
        region = r
        outline(r)
        window?.invalidateCursorRects(for: self)
    }
    private func outline(_ r: CGRect?) {
        dim.isHidden = r == nil; edge.isHidden = r == nil
        guard let r else { return }
        let q = view(r), all = CGMutablePath()
        all.addRect(bounds); all.addRect(q)
        dim.path = all
        edge.path = CGPath(rect: q.insetBy(dx: -0.75, dy: -0.75), transform: nil)
    }
    private func view(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX * bounds.width, y: r.minY * bounds.height, width: r.width * bounds.width, height: r.height * bounds.height)
    }
    private func share(_ p: NSPoint) -> CGPoint {
        CGPoint(x: min(max(p.x / max(1, bounds.width), 0), 1), y: min(max(p.y / max(1, bounds.height), 0), 1))
    }
    private static func between(_ a: CGPoint, _ b: CGPoint) -> CGRect { CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)) }

    /// The edges within reach of a point, -1, 0 or 1 across and down; nil for none.
    private func edges(at p: NSPoint) -> (x: Int, y: Int)? {
        guard let q = region.map(view), q.insetBy(dx: -5, dy: -5).contains(p) else { return nil }
        let x = abs(p.x - q.minX) <= 5 ? -1 : abs(p.x - q.maxX) <= 5 ? 1 : 0, y = abs(p.y - q.minY) <= 5 ? -1 : abs(p.y - q.maxY) <= 5 ? 1 : 0
        return x == 0 && y == 0 ? nil : (x, y)
    }

    override func resetCursorRects() {
        cursor(.crosshair, over: bounds)
        guard let q = region.map(view) else { return }
        // A PART UNDER 10 POINTS ACROSS OR DOWN HAS NO MIDDLE: its edges' reach covers it, and the inset is the null
        // rectangle, whose origin is infinite. AppKit takes no such rectangle: it raised, and Omni quit in the
        // middle of a drag that began narrow (issue #36).
        cursor(.openHand, over: q.insetBy(dx: 5, dy: 5))
        let across = CGSize(width: 10, height: max(0, q.height - 10)), down = CGSize(width: max(0, q.width - 10), height: 10)
        for x in [q.minX, q.maxX] { cursor(.resizeLeftRight, over: CGRect(origin: CGPoint(x: x - 5, y: q.minY + 5), size: across)) }
        for y in [q.minY, q.maxY] { cursor(.resizeUpDown, over: CGRect(origin: CGPoint(x: q.minX + 5, y: y - 5), size: down)) }
        if #available(macOS 15, *) {
            for (x, y, at) in [(q.minX, q.minY, NSCursor.FrameResizePosition.topLeft), (q.maxX, q.minY, .topRight), (q.minX, q.maxY, .bottomLeft), (q.maxX, q.maxY, .bottomRight)] {
                cursor(.frameResize(position: at, directions: .all), over: CGRect(x: x - 5, y: y - 5, width: 10, height: 10))
            }
        }
    }
    /// A cursor over a rectangle that has an inside. Every one of this view's goes through here: one with no
    /// inside is nobody's cursor, and one that is not finite is an exception in AppKit.
    private func cursor(_ c: NSCursor, over r: CGRect) {
        guard !r.isEmpty, r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite else { return }
        addCursorRect(r, cursor: c)
    }

    override func mouseDown(with event: NSEvent) {
        guard pixels != nil else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if let e = edges(at: p), let region { press = .edge(region, x: e.x, y: e.y); return }
        let inside = region.map { view($0).contains(p) } ?? false
        if inside || event.modifierFlags.contains(.option) {
            if !inside { selected(nil) }
            press = picture().map { .carry(event.locationInWindow, $0) }
            return
        }
        press = .mark(from: share(p), moved: false)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil), at = share(p)
        switch press {
        case .carry(let from, let file):
            guard hypot(event.locationInWindow.x - from.x, event.locationInWindow.y - from.y) >= 4 else { return }
            press = nil
            carry(file, at: p, event)
        case .mark(let from, let moved):
            let r = Self.between(from, at), q = view(r)
            guard moved || max(q.width, q.height) >= 4 else { return }
            press = .mark(from: from, moved: true)
            selected(r)
        case .edge(let was, let x, let y):
            // The edge across from the one held stays.
            let a = CGPoint(x: x < 0 ? was.maxX : was.minX, y: y < 0 ? was.maxY : was.minY)
            let b = CGPoint(x: x == 0 ? was.maxX : at.x, y: y == 0 ? was.maxY : at.y)
            selected(Self.between(a, b))
        case nil: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let was = press
        press = nil
        let q = region.map(view) ?? .zero, large = q.width >= 8 && q.height >= 8
        switch was {
        case .mark(_, let moved):
            guard moved, large else { selected(nil); return }   // a click beside it, or a slip of the hand
            // What a part is for is in its menu: it opens as the part is made.
            if let menu = pictureMenu() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        case .edge: if !large { selected(nil) }
        case .carry, nil: break   // a click inside it leaves it
        }
    }

    /// Over the part selected, its menu; beside it, the shot's.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard pixels != nil else { return nil }
        window?.makeFirstResponder(self)
        if let q = region.map(view), !q.insetBy(dx: -5, dy: -5).contains(convert(event.locationInWindow, from: nil)) { selected(nil) }
        return pictureMenu()
    }

    override func cancelOperation(_ sender: Any?) { if region != nil { selected(nil) } }
    override func selectAll(_ sender: Any?) { if pixels != nil { selected(CGRect(x: 0, y: 0, width: 1, height: 1)) } }
    @objc func copy(_ sender: Any?) { copyPicture() }

    // MARK: Dragging it out

    private func carry(_ file: ShotDragFile, at p: NSPoint, _ event: NSEvent) {
        guard let url = file.wait(), let image = NSImage(contentsOf: url), image.size.width > 0 else { return }
        // A small picture of it under the pointer, as the Finder drags an image file.
        let width = min(region.map { view($0).width } ?? bounds.width, 220), height = width * image.size.height / image.size.width
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(NSRect(x: p.x - width / 2, y: p.y - height / 2, width: width, height: height), contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

private struct ShotSurface: NSViewRepresentable {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(OCRSession.self) private var ocr: OCRSession
    let state: ScreenTimelineState
    func makeNSView(context: Context) -> ShotSurfaceView {
        let view = ShotSurfaceView(frame: .zero), model = model, ocr = ocr
        view.selected = { [weak state] in state?.select(region: $0) }
        view.picture = { [weak state] in state?.picture() }
        view.copyPicture = { [weak state] in state?.copyPicture() }
        view.pictureMenu = { [weak state] in
            guard let state else { return nil }
            // The same items as SwiftUI builds them for a file in a list. Before macOS 14.4 it cannot hand
            // them to AppKit: a right-click finds them in the pane's own menu, and none opens by itself.
            guard #available(macOS 14.4, *) else { return nil }
            _ = state.picture()   // written while the menu is read
            return NSHostingMenu(rootView: ShotMenu(state: state).environment(model).environment(ocr))
        }
        state.attach(view)
        return view
    }
    func updateNSView(_ view: ShotSurfaceView, context: Context) {}
}

/// The Screenshots place with no query: the shot, and under it the day as a track.
struct ScreenTimeline: View {
    @Environment(AppModel.self) private var model: AppModel
    /// A linked Mac's, by its id; nil is this Mac's.
    var peer: String? = nil
    /// Made on first appearance, never as the property's initial value (ui.md, "Renders per step").
    @State private var state: ScreenTimelineState?

    var body: some View {
        let _ = UIProbe.count("body.ScreenTimeline")
        Group {
            if let state {
                if state.loaded, state.shots.isEmpty {
                    CenteredStatus(symbol: CenteredStatus.moleEmpty,
                                   title: String(localized: "No screenshots yet", comment: "Empty state of the screenshot timeline: nothing has been recorded"),
                                   subtitle: peer == nil && model.screenshotsEnabled
                                       ? String(localized: "Omni takes one when you use the Mac.", comment: "Under \"No screenshots yet\" on the screenshot timeline: \"one\" is a screenshot") : "")
                } else if let failure = state.failure {
                    CenteredStatus(symbol: CenteredStatus.moleSad, title: failure, subtitle: "", showSpinner: false,
                                   action: (String(localized: "Try Again", comment: "Button under a linked Mac's screenshot timeline that could not be read: asks again"), { state.reload() }))
                } else {
                    ShotPane(state: state)
                        .safeAreaInset(edge: .bottom, spacing: 0) { TimelineBar(state: state) }
                        .background(TimelineKeys(state: state) { if peer == nil { ScreenshotsDelete.confirm(model, state, .shot) } })
                }
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if state == nil { state = ScreenTimelineState(peer.map { .linked($0, model.link.served) } ?? .here(AppModel.screenHistory)) }
            if !goToTarget() { state?.reload() }
        }
        .onChange(of: model.screenshotsRevision) { _, _ in if peer == nil { state?.reload() } }
        .onChange(of: model.screenshotTargetTick) { _, _ in _ = goToTarget() }
        .task {
            while peer != nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { state?.lookForNewer() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfShot)) { note in
            guard let state, let text = note.object as? String else { return }
            let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts.first {
            case "select":
                let n = Int(parts.last ?? "") ?? 0
                state.select(n < 0 ? state.shots.count + n : n)
            case "scrub": state.perfScrub(Int(parts.last ?? "") ?? 60) { omniPerfLog("shotscrub done") }
            case "day": state.stepDay(Int(parts.last ?? "") ?? 0)
            case "display":
                let n = Int(parts.last ?? "") ?? 0
                if state.displays.indices.contains(n) { state.reload(display: state.displays[n]) }
            case "zoom":
                if parts.last == "reset" { state.showWholeDay() } else { state.zoomAboutSelection(by: Double(parts.last ?? "") ?? 2) }
            case "pan": state.pan(by: Double(parts.last ?? "") ?? 0)
            case "dragfile": state.perfDragFile()
            case "region":   // x,y,w,h in shares of the shot, as a drag over it selects; none
                let v = (parts.last ?? "").split(separator: ",").compactMap { Double($0) }
                state.select(region: v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : nil)
            case "press": state.perfPress(parts.last ?? "")
            case "menu": state.perfMenu()   // the titles of the menu a right-click on it opens
            case "similar":   // that menu's Find Similar
                if let f = state.picture(), state.region != nil || state.shot?.indexed != true { model.searchByPicture(f) }
                else if let p = state.pathOfShown() { model.searchBySimilar(to: p) }
            case "delete":   // shot | session | day, without the confirmation
                guard let scope = ScreenTimelineState.DeleteScope(rawValue: parts.last ?? "") else { break }
                state.deletion(scope) { d in
                    omniPerfLog("shot-delete asked scope=\(scope.rawValue) shots=\(d?.shots ?? 0)")
                    if let d { model.deleteScreenshots(from: d.from, to: d.to, display: d.display) }
                }
            case "deleteask":   // the same, asked for as the toolbar does (`promptanswer` answers it)
                guard let scope = ScreenTimelineState.DeleteScope(rawValue: parts.last ?? "") else { break }
                ScreenshotsDelete.confirm(model, state, scope)
            default: break
            }
        }
    }

    /// The shot the timeline was opened at, if it was.
    private func goToTarget() -> Bool {
        if peer != nil {
            guard let path = model.linkedShotTarget else { return false }
            model.linkedShotTarget = nil
            state?.go(toPath: path)
            return true
        }
        guard let shot = model.takeScreenshotTarget() else { return false }
        state?.go(to: shot)
        return true
    }
}

/// The shot, fitted, with the corners and the lift of a Quick Look preview.
private struct ShotPane: View {
    let state: ScreenTimelineState

    var body: some View {
        let _ = UIProbe.count("body.ShotPane")
        ShotSurface(state: state)
            .aspectRatio(state.pixelSize, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
            .overlay { if state.linked { ShotWait(state: state) } }
            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .contextMenu { ShotMenu(state: state) }
            .accessibilityElement()
            .accessibilityLabel("Screenshot")
            .modifier(SpokenShot(state: state))
    }
}

/// A linked Mac's shot that is taking its time. A view of its own: `waiting` read in the pane's body would run it.
private struct ShotWait: View {
    let state: ScreenTimelineState
    var body: some View {
        if state.waiting { ProgressView().controlSize(.small).padding(10).glassChip(interactive: false) }
    }
}

/// The shown shot's time and window as an element's VoiceOver value, so a step along the timeline
/// is announced. A modifier with a body of its own: read in the pane's or the track's body,
/// `state.shot` would run that body again for every shot stepped to.
private struct SpokenShot: ViewModifier {
    let state: ScreenTimelineState
    func body(content: Content) -> some View {
        content.accessibilityValue(ShotCaption.spoken(state.shot))
    }
}

/// THE FILE MENU, for what is on the timeline (`FileMenuItems`): the part of the shot that is selected, or all of it.
/// A shot the index holds goes by its path, so Find Similar takes the vector it has and Generate Tags and its link
/// are there; any other is a picture file like one in a folder.
private struct ShotMenu: View {
    @Environment(AppModel.self) private var model: AppModel
    let state: ScreenTimelineState

    var body: some View {
        if let shot = state.shot {
            let path = state.region == nil && shot.indexed ? state.pathOfShown() : nil   // a linked Mac's: a picture
            FileMenuItems(path: path ?? "", kind: FileKind.image.rawValue, picture: .init(file: { state.picture() }, copy: { state.copyPicture() }))
            if state.region == nil, !state.linked {
                Divider()
                Menu {
                    Button("This Screenshot\u{2026}") { ScreenshotsDelete.confirm(model, state, .shot) }
                    Button("This Session\u{2026}") { ScreenshotsDelete.confirm(model, state, .session) }
                    Button("This Day\u{2026}") { ScreenshotsDelete.confirm(model, state, .day) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

private enum ShotCaption {
    static func subject(_ shot: ScreenHistory.Shot) -> String {
        [shot.app, shot.title].filter { !$0.isEmpty }.joined(separator: " - ")
    }
    static func time(_ shot: ScreenHistory.Shot) -> String {
        Date(timeIntervalSince1970: shot.time).formatted(date: .omitted, time: .standard)
    }
    static func spoken(_ shot: ScreenHistory.Shot?) -> String {
        guard let shot else { return "" }
        return [time(shot), subject(shot)].filter { !$0.isEmpty }.joined(separator: ", ")
    }
    /// `today`: AppModel.calendarDay, so a timeline left open over midnight is worded again.
    static func day(_ day: Date, today: Date) -> String {
        switch SidebarFolds.daysBack(day, from: today) {
        case 0: return String(localized: "Today", comment: "The day shown on the screenshot timeline, in its day menu and in a delete confirmation")
        case 1: return String(localized: "Yesterday", comment: "The day shown on the screenshot timeline, in its day menu and in a delete confirmation")
        default: return day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
    }
}

/// The controls under the shot: the day, what the shot shows, and the track. One Liquid Glass
/// surface, the controls inside it plain (ui.md, "Liquid Glass").
private struct TimelineBar: View {
    let state: ScreenTimelineState

    var body: some View {
        let _ = UIProbe.count("body.TimelineBar")
        GlassGroup {
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    DayPicker(state: state)
                    Spacer(minLength: 8)
                    ShotLabel(state: state)
                    Spacer(minLength: 8)
                    ShotCount(state: state)
                }
                TimelineTrack(state: state)
            }
            .padding(.horizontal, 16)
            .padding(.top, 9)
            .padding(.bottom, 8)
            .glassPanel(cornerRadius: 18)
            .chipShadow()
        }
        .frame(maxWidth: 860)
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }
}

private struct DayPicker: View {
    @Environment(AppModel.self) private var model: AppModel
    let state: ScreenTimelineState

    private var index: Int? { state.day.flatMap { state.days.firstIndex(of: $0) } }

    var body: some View {
        let _ = UIProbe.count("body.DayPicker")
        let today = model.calendarDay
        HStack(spacing: 2) {
            Button { state.stepDay(-1) } label: { Image(systemName: "chevron.backward").modifier(GlyphHitArea()) }
                .disabled((index ?? 0) == 0)
                .help("Previous day")
                .accessibilityLabel("Previous day")
            Menu {
                ForEach(state.days.reversed(), id: \.self) { day in
                    Toggle(ShotCaption.day(day, today: today), isOn: Binding(get: { state.day == day }, set: { _ in state.reload(day: day) }))
                }
                if state.displays.count > 1 {
                    Divider()
                    ForEach(Array(state.displays.enumerated()), id: \.element) { n, display in
                        Toggle("Display \(n + 1)", isOn: Binding(get: { state.display == display },
                                                                 set: { _ in state.reload(display: display) }))
                    }
                }
            } label: {
                Text(state.day.map { ShotCaption.day($0, today: today) } ?? "").font(.callout.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Button { state.stepDay(1) } label: { Image(systemName: "chevron.forward").modifier(GlyphHitArea()) }
                .disabled(index.map { $0 >= state.days.count - 1 } ?? true)
                .help("Next day")
                .accessibilityLabel("Next day")
        }
        .buttonStyle(.borderless)
        .frame(minWidth: 150, alignment: .leading)
    }
}

private struct ShotLabel: View {
    let state: ScreenTimelineState

    var body: some View {
        let _ = UIProbe.count("body.ShotLabel")
        if let shot = state.shot {
            HStack(spacing: 8) {
                Text(ShotCaption.time(shot)).font(.callout.monospacedDigit().weight(.medium))
                let subject = ShotCaption.subject(shot)
                if !subject.isEmpty {
                    Text(subject).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .help(ShotCaption.subject(shot))
        }
    }
}

private struct ShotCount: View {
    let state: ScreenTimelineState

    var body: some View {
        let _ = UIProbe.count("body.ShotCount")
        if let selected = state.selected {
            Text("\((selected + 1).formatted()) of \(state.shots.count.formatted())", comment: "Under the screenshot timeline: the number of the screenshot shown, of the day's screenshots, e.g. \"12 of 340\"")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 150, alignment: .trailing)
        }
    }
}

/// The day, true to time: a point per shot (the shots the index holds drawn larger), the hours
/// under them, and the playhead. Drag anywhere on it; pinch or scroll up and down to zoom into a
/// stretch of the day, scroll sideways to move along it.
private struct TimelineTrack: View {
    let state: ScreenTimelineState

    static let inset: CGFloat = 6

    var body: some View {
        let _ = UIProbe.count("body.TimelineTrack")
        let range = state.span
        let zoomed = state.window != nil
        GeometryReader { geo in
            let inset = Self.inset
            let width = max(1, geo.size.width - inset * 2)
            ZStack(alignment: .topLeading) {
                TrackPoints(shots: state.shots, span: range, day: zoomed ? state.daySpan : nil, inset: inset).equatable()
                Playhead(state: state, span: range, inset: inset, width: width)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let f = min(max((value.location.x - inset) / width, 0), 1)
                state.select(nearest: range.lowerBound + Double(f) * (range.upperBound - range.lowerBound))
            })
        }
        .frame(height: 38)
        .background(TrackZoom(state: state))
        .contextMenu {
            Button { state.zoomAboutSelection(by: 2) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                .keyboardShortcut("=", modifiers: .command)
            Button { state.zoomAboutSelection(by: 0.5) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                .keyboardShortcut("-", modifiers: .command).disabled(!zoomed)
            Button { state.showWholeDay() } label: { Label("Show Whole Day", systemImage: "arrow.counterclockwise") }
                .keyboardShortcut("0", modifiers: .command).disabled(!zoomed)
        }
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .modifier(SpokenShot(state: state))
        .accessibilityAdjustableAction { direction in
            state.step(direction == .increment ? 1 : -1)
        }
    }
}

/// Pinch and scroll over the track. A local monitor, as the arrow keys have: the track is drawn
/// by SwiftUI, which hands a view neither a scroll wheel nor where a pinch is.
private struct TrackZoom: NSViewRepresentable {
    let state: ScreenTimelineState

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.install(state, over: view)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.uninstall() }
    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        private var monitor: Any?

        func install(_ state: ScreenTimelineState, over view: NSView) {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak state, weak view] event in
                // Local monitors run on the main thread, where this closure is isolated.
                guard let state, let view, event.window === view.window else { return event }
                let p = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(p) else { return event }
                let width = max(1, view.bounds.width - TimelineTrack.inset * 2)
                let f = Double(min(max((p.x - TimelineTrack.inset) / width, 0), 1))
                if event.type == .magnify {
                    state.zoom(by: 1 + Double(event.magnification), around: f)
                    return nil
                }
                // A wheel turns in lines, a trackpad in points.
                let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
                let dx = event.scrollingDeltaX * unit, dy = event.scrollingDeltaY * unit
                if abs(dx) > abs(dy) { state.pan(by: Double(-dx / width)) }
                else if dy != 0 { state.zoom(by: exp(Double(dy) * 0.01), around: f) }
                return nil
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Drawn once per listing, not per drag: it reads the shots and never the selection.
private struct TrackPoints: View, Equatable {
    let shots: [ScreenHistory.Shot]
    let span: ClosedRange<Double>
    /// The whole day when the track is zoomed into part of it: drawn as a bar over the points,
    /// the part shown marked on it.
    let day: ClosedRange<Double>?
    let inset: CGFloat

    static let rowHeight: CGFloat = 22

    var body: some View {
        let _ = UIProbe.count("body.TrackPoints")
        Canvas { context, size in
            let width = max(1, size.width - inset * 2)
            let length = span.upperBound - span.lowerBound
            let y = Self.rowHeight / 2
            var rail = Path()
            rail.addRoundedRect(in: CGRect(x: inset, y: y - 0.5, width: width, height: 1), cornerSize: CGSize(width: 0.5, height: 0.5))
            context.fill(rail, with: .style(.quaternary))

            if let day {
                let whole = day.upperBound - day.lowerBound
                let from = inset + CGFloat((span.lowerBound - day.lowerBound) / whole) * width
                let shown = max(8, CGFloat(length / whole) * width)
                var all = Path(), part = Path()
                all.addRoundedRect(in: CGRect(x: inset, y: 0, width: width, height: 2), cornerSize: CGSize(width: 1, height: 1))
                part.addRoundedRect(in: CGRect(x: min(from, inset + width - shown), y: 0, width: shown, height: 2), cornerSize: CGSize(width: 1, height: 1))
                context.fill(all, with: .style(.quaternary))
                context.fill(part, with: .style(.secondary))
            }

            // One mark per point of width: a day of shots 5 s apart is several to a point.
            let columns = Int(width.rounded(.up)) + 1
            var any = [Bool](repeating: false, count: columns), indexed = [Bool](repeating: false, count: columns)
            var first = 0, end = shots.count
            while first < end {
                let mid = (first + end) / 2
                if shots[mid].time < span.lowerBound { first = mid + 1 } else { end = mid }
            }
            for shot in shots[first...] {
                if shot.time > span.upperBound { break }
                let c = min(columns - 1, max(0, Int(saturating: ((shot.time - span.lowerBound) / length * Double(width)).rounded())))
                any[c] = true
                if shot.indexed { indexed[c] = true }
            }
            var plain = Path(), marked = Path()
            for c in 0 ..< columns where any[c] {
                let x = inset + CGFloat(c)
                if indexed[c] { marked.addEllipse(in: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)) }
                else { plain.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)) }
            }
            context.fill(plain, with: .style(.tertiary))
            context.fill(marked, with: .style(.secondary))

            // The hours, or parts of one on a short day.
            let step: Double = length <= 360 ? 60 : length <= 1800 ? 300 : length <= 2 * 3600 ? 900 : length <= 8 * 3600 ? 3600 : 2 * 3600
            let zone = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: span.lowerBound)))
            var t = ((span.lowerBound + zone) / step).rounded(.up) * step - zone
            var lastLabelEnd = -CGFloat.infinity
            while t <= span.upperBound {
                let x = inset + CGFloat((t - span.lowerBound) / length) * width
                var tick = Path()
                tick.addRect(CGRect(x: x - 0.5, y: Self.rowHeight - 3, width: 1, height: 3))
                context.fill(tick, with: .style(.quaternary))
                let date = Date(timeIntervalSince1970: t)
                let text = context.resolve(Text(date.formatted(date: .omitted, time: .shortened))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary))
                let w = text.measure(in: size).width
                let left = min(max(x - w / 2, 0), size.width - w)
                if left >= lastLabelEnd + 8 {
                    context.draw(text, at: CGPoint(x: left, y: Self.rowHeight + 1), anchor: .topLeading)
                    lastLabelEnd = left + w
                }
                t += step
            }
        }
    }
}

private struct Playhead: View {
    let state: ScreenTimelineState
    let span: ClosedRange<Double>
    let inset: CGFloat
    let width: CGFloat

    var body: some View {
        let _ = UIProbe.count("body.Playhead")
        if let shot = state.shot, span.contains(shot.time) {
            let x = inset + CGFloat((shot.time - span.lowerBound) / (span.upperBound - span.lowerBound)) * width
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 4, height: TrackPoints.rowHeight - 2)
                .shadow(color: .black.opacity(0.2), radius: 1.5, y: 0.5)
                .offset(x: x - 2, y: 1)
                .allowsHitTesting(false)
        }
    }
}

/// A borderless button is hit only on its glyph, and a chevron is 8 points wide. The glyph keeps
/// its place and its neighbours theirs; the area that answers the pointer is 6 points larger on
/// each side.
private struct GlyphHitArea: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(6).contentShape(.rect).padding(-6)
    }
}

/// Left and right step a shot, with Option to the next one the index holds and with Command to
/// either end of the day; Command with = - 0 zooms the track; Command-Delete deletes the shot:
/// whichever part of the window has focus, except a text field.
private struct TimelineKeys: NSViewRepresentable {
    let state: ScreenTimelineState
    let delete: @MainActor () -> Void

    func makeNSView(context: Context) -> NSView {
        context.coordinator.install(state, delete: delete)
        return NSView(frame: .zero)
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.uninstall() }
    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        private var monitor: Any?

        func install(_ state: ScreenTimelineState, delete: @escaping @MainActor () -> Void) {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak state] event in
                // Local monitors run on the main thread, where this closure is isolated.
                // THE ZOOM KEYS BY WHAT THEY TYPE, never by where they sit: key codes 24 and 27 are
                // "=" and "-" on a US keyboard and the accent and sharp-s keys on a German one,
                // where the key marked "-" did nothing while the track's menu named it. The arrows
                // and Delete are the same keys on every layout.
                let typed = event.charactersIgnoringModifiers ?? ""
                let zoom: Double? = typed == "=" || typed == "+" ? 2 : typed == "-" ? 0.5 : typed == "0" ? 0 : nil
                guard let state, [123, 124, 51].contains(event.keyCode) || zoom != nil,
                      let window = NSApp.keyWindow, window.identifier?.rawValue.hasPrefix("main") ?? false,
                      !(window.firstResponder is NSText) else { return event }
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if event.keyCode != 123, event.keyCode != 124 {
                    // Zoom with or without Shift (where "=" or "0" is a shifted key, and as Zoom In
                    // is everywhere); Delete with Command alone.
                    guard flags == .command || (zoom != nil && flags == [.command, .shift]), state.shot != nil else { return event }
                    switch zoom {
                    case 0?: state.showWholeDay()
                    case let factor?: state.zoomAboutSelection(by: factor)
                    case nil: delete()
                    }
                    return nil
                }
                let forward = event.keyCode == 124
                if flags == .command { state.selectEnd(last: forward) }
                else if flags == .option { state.stepIndexed(forward: forward) }
                else if flags.isEmpty { state.step(forward ? 1 : -1) }
                else { return event }
                return nil
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// A MODAL PROMPT ASKED FOR FROM A MAIN-ACTOR JOB IS RUN BY THE RUN LOOP, NOT INSIDE THE JOB.
/// `runModal()` turns the run loop until it is answered. Entered from inside a job of the main
/// queue (a `Task { @MainActor }`, a `DispatchQueue.main.async`), that job has not returned, and
/// the queue runs nothing behind it: for as long as "Delete this screenshot?" stayed up no
/// main-actor job ran, not a pass's progress or its end, not an agent's request that reads the
/// model. In a probe, 0 of 20 main-queue jobs ran while a modal loop entered that way was up and
/// a MainActor job waited for its end; entered from a block the run loop performs, 20 of 20 ran.
/// The prompt is the same prompt.
@MainActor
enum ModalPrompt {
    static func run(_ alert: NSAlert, then done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { done(alert.runModal()) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// On the window the question is about, as macOS asks it; alone only when there is none, or it
    /// has a sheet up already.
    static func sheet(_ alert: NSAlert, then done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil, !window.isSheet else { return run(alert, then: done) }
        alert.beginSheetModal(for: window) { r in MainActor.assumeIsolated { done(r) } }
    }

    static func response(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { answered in run(alert) { answered.resume(returning: $0) } }
    }
}

/// Confirmation for deleting every screenshot, shared by the sidebar and Settings.
@MainActor
enum ScreenshotsClear {
    static func confirm(_ model: AppModel) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear all screenshots?", comment: "Title of the confirmation before the whole screenshot history is deleted")
        alert.addButton(withTitle: String(localized: "Clear Screenshots", comment: "Destructive button of the confirmation: deletes the whole screenshot history"))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes a confirmation and does nothing"))
        alert.buttons.first?.hasDestructiveAction = true
        ModalPrompt.sheet(alert) { if $0 == .alertFirstButtonReturn { model.clearScreenshots() } }
    }
}

/// Confirmation for deleting one shot, the session around it, or its day.
@MainActor
enum ScreenshotsDelete {
    static func confirm(_ model: AppModel, _ state: ScreenTimelineState, _ scope: ScreenTimelineState.DeleteScope) {
        state.deletion(scope) { deletion in
            guard let d = deletion, d.shots > 0 else { return }
            let alert = NSAlert()
            let clock = Date.FormatStyle(date: .omitted, time: .shortened)
            let from = Date(timeIntervalSince1970: d.from), to = Date(timeIntervalSince1970: d.to)
            switch d.scope {
            case .shot:
                alert.messageText = String(localized: "Delete this screenshot?", comment: "Title of the confirmation before one screenshot of the timeline is deleted")
                alert.informativeText = from.formatted(date: .omitted, time: .standard)
            case .session:
                alert.messageText = String(localized: "Delete this session?", comment: "Title of the confirmation before a session is deleted: the run of screenshots around the one shown")
                // One screenshot has a time and no span: a sentence of its own, not a plural of the other.
                alert.informativeText = d.shots == 1
                    ? String(localized: "1 screenshot, \(from.formatted(clock))", comment: "Under \"Delete this session?\" when the session is a single screenshot: its time of day")
                    : String(localized: "\(d.shots) screenshots, \(from.formatted(clock)) to \(to.formatted(clock))",
                             comment: "Under \"Delete this session?\": how many screenshots (2 or more), then the times of day of the first and the last")
            case .day:
                let day = ShotCaption.day(from, today: model.calendarDay)
                alert.messageText = String(localized: "Delete this day?", comment: "Title of the confirmation before a whole day of screenshots is deleted")
                alert.informativeText = String(localized: "\(day), \(d.shots) screenshots",
                                               comment: "Plural. One: \"Today, 1 screenshot\". Under \"Delete this day?\": the day (Today, Yesterday or a date) and how many screenshots it has")
            }
            alert.addButton(withTitle: String(localized: "Delete", comment: "Destructive button (verb) of a confirmation: deletes the screenshot, session or day asked about"))
            alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes a confirmation and does nothing"))
            alert.buttons.first?.hasDestructiveAction = true
            // A session's or a day's span is worked out off the main thread and comes back in a job
            // of the main queue: the prompt is not run inside it (ModalPrompt).
            ModalPrompt.sheet(alert) { answer in
                if answer == .alertFirstButtonReturn { model.deleteScreenshots(from: d.from, to: d.to, display: d.display) }
            }
        }
    }
}

extension Notification.Name {
    static let omniPerfShot = Notification.Name("omni.perf.shot")
}
