import Foundation
import IOKit

/// What the whole Mac draws right now, in watts: the system total its own power controller keeps (`PSTR`), read as the
/// menu bar monitors read it, with no privilege. For the benchmark and nothing else in the app. Every Apple silicon Mac
/// has it, on battery or not; a Mac that does not answer has no power numbers and every other one.
///
/// The whole Mac's and not Omni's: what Omni adds is the draw under load less the draw at rest right before and after.
/// The chip's counters by unit (IOReport, `Tools/ane/powerlog.swift`) are not used: macOS 27 keeps the GPU's only, so
/// the Neural Engine read as nothing.
final class PowerProbe {
    private struct Message {
        var key: UInt32 = 0
        var version: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var limits: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var size: UInt32 = 0, type: UInt32 = 0, attributes: UInt8 = 0
        var pad: (UInt8, UInt8, UInt8) = (0, 0, 0)
        var result: UInt8 = 0, status: UInt8 = 0, command: UInt8 = 0, pad2: UInt8 = 0
        var index: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }
    private var connection: io_connect_t = 0
    private let key = "PSTR".utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

    init?() {
        guard MemoryLayout<Message>.stride == 80 else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        guard let w = watts(), w > 0 else { IOServiceClose(connection); return nil }
    }
    deinit { IOServiceClose(connection) }

    private func call(_ message: Message) -> Message? {
        var input = message, output = Message(), size = MemoryLayout<Message>.stride
        let r = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Message>.stride, &output, &size)
        return r == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    func watts() -> Double? {
        var ask = Message(); ask.key = key; ask.command = 9          // what the key holds
        guard let info = call(ask), info.size == 4, info.type == "flt ".utf8.reduce(UInt32(0), { $0 << 8 | UInt32($1) }) else { return nil }
        var read = Message(); read.key = key; read.size = 4; read.command = 5
        guard let answer = call(read) else { return nil }
        let w = Double(withUnsafeBytes(of: answer.bytes) { $0.loadUnaligned(as: Float.self) })
        return w.isFinite && w >= 0 ? w : nil
    }

    /// Readings over `seconds`, one each time the controller has a new one (once a second), or fewer when `goOn` ends it.
    func sample(_ seconds: Double, while goOn: () -> Bool = { true }) -> [Double] {
        var out: [Double] = [], last = -1.0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, goOn() {
            if let w = watts(), w != last { out.append(w); last = w }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return out
    }
}
