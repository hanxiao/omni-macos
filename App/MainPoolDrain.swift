import AppKit

/// THE MAIN THREAD'S AUTORELEASE POOL IS EMPTIED WHEN THE APP HANDLES AN EVENT, AND ONLY THEN.
///
/// AppKit's loop makes a pool, waits for an event, handles it and drains the pool. Everything the
/// main thread does while it waits (a timer, a main-queue block, a SwiftUI update after a value it
/// observes changed) autoreleases into that same pool, which goes when the next event has been
/// handled. With Omni in front that is the next move of the pointer. Left behind other windows
/// while it indexes, records and answers agents, no event comes for hours, and whatever those
/// updates let go of is kept: a list that was replaced stays whole, rows, cells and laid-out text.
/// Found on an isolated instance driven by the perf script, which sends no events: every visit to
/// Recents left its 36 cells behind, 4.7 MB a visit, each of them referenced from the pool's page
/// and from nowhere else (`leaks --trace`; docs/notes/ui.md, "The pool nothing drained").
///
/// So when the main run loop has done something and is about to wait again, and no event has been
/// handled for `quiet` seconds, an empty event is posted: the loop comes round once more, handles
/// it, and the pool is drained. Nothing is posted while the loop only waits, so an idle Omni is
/// not woken for this; one that works in the background handles one empty event every `quiet`
/// seconds at most.
@MainActor
enum MainPoolDrain {
    /// How long what the main thread released may wait for an event before one is made for it.
    static let quiet: TimeInterval = 5
    /// What marks the empty event as this one's (an application-defined event's subtype).
    private static let subtype: Int16 = 0x4F44

    private static var observer: CFRunLoopObserver?
    /// The loop woke for something other than the empty event since the pool was last drained.
    private static var worked = false
    /// The wake that follows a post is for the posted event, not work.
    private static var awaitingOwn = false
    private static var lastDrain: TimeInterval = 0
    private static var later: Timer?
    /// Empty events posted so far (`dumpui`).
    private(set) static var posted = 0

    /// `-omni.mainPoolDrain NO` leaves the pool to the events that come, as through 0.20.6: the
    /// other arm of the measurement.
    static func install() {
        guard observer == nil, UserDefaults.standard.object(forKey: "omni.mainPoolDrain") == nil
                || UserDefaults.standard.bool(forKey: "omni.mainPoolDrain") else { return }
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        // The default mode only: a menu, a drag or a modal panel runs its own loop on its own
        // events, and an event posted into one of those waits for the loop that would take it.
        let made = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 0) { _, activity in
            MainActor.assumeIsolated {
                if activity == .afterWaiting {
                    if awaitingOwn { awaitingOwn = false } else { worked = true }
                } else {
                    beforeWaiting()
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), made, .defaultMode)
        observer = made
    }

    private static func beforeWaiting() {
        guard worked, let app = NSApp else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // An event the user caused drained the pool when it was handled.
        if let handled = app.currentEvent?.timestamp, handled > lastDrain { lastDrain = min(handled, now) }
        let wait = lastDrain + quiet - now
        guard wait <= 0 else {
            // Work soon after a drain, and maybe none after it: looked at again when the wait is up.
            if later == nil {
                later = Timer.scheduledTimer(withTimeInterval: wait + 0.05, repeats: false) { _ in
                    MainActor.assumeIsolated { later = nil }
                }
            }
            return
        }
        post()
    }

    /// Post the empty event now (also the perf script's `pump`).
    static func post() {
        guard let app = NSApp,
              let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                             subtype: subtype, data1: 0, data2: 0) else { return }
        worked = false
        awaitingOwn = true
        lastDrain = ProcessInfo.processInfo.systemUptime
        posted += 1
        app.postEvent(event, atStart: false)
    }
}
