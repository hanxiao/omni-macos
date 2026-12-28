import Foundation
import Darwin
import IOKit
import IOKit.ps
import Metal
import MLX

// Machine facts and run-time conditions for the paper benchmark's export.
//
// Deliberately NOT part of HardwareProfile: that struct is the wire contract of the /omni/profiling
// upload and its shape must not move. Everything new lives here.
//
// The static facts answer "which machine produced this row". The sampled ones answer what the
// machine was doing while it measured: thermal state, power, swap, memory pressure, and how much of
// the CPU and the GPU other processes used. The benchmark never waits for these to go quiet (Omni
// runs beside its owner's work, so that is where it is measured); it records them with every case,
// and the paper and the site show them next to the numbers.
//
// PRIVACY: this text gets pasted into a chat. No hostname, no username, no serial, no file paths,
// and deliberately NO process names - only a COUNT of busy processes.

/// One sample of the machine's run-time condition. Cheap enough to take at every case boundary.
public struct SystemSnapshot: Sendable, Codable {
    public var thermal: String            // nominal | fair | serious | critical
    public var lowPowerMode: Bool
    public var powerSource: String        // ac | battery | unknown
    public var batteryPercent: Int?
    public var batteryCharging: Bool?
    public var loadAvg1m: Double
    public var loadAvg5m: Double
    public var loadAvg15m: Double
    public var swapUsedMB: Double
    /// Free + file-backed + purgeable: the pages the kernel can hand out without compressing or
    /// swapping anything (vm_stat's "Pages free", "File-backed pages", "Pages purgeable"). Was free + inactive + speculative, which left
    /// out the page cache a case had just read (active file pages, dropped at no cost) and counted
    /// idle app memory (inactive anonymous, which has to be compressed or swapped). The memory gate
    /// reads this right after the query case has warmed a million-row store, and on a 16 GB M4
    /// search-under-writes produced no rows in bench-v6.
    public var memFreeMB: Double
    public var memPressureLevel: Int      // 1 normal / 2 warn / 4 critical (-1 unknown)
    /// Cumulative pages read back from swap, system-wide, in MB. A DIFFERENCE of two snapshots is
    /// paging that someone waited on; swap USED only grows when the kernel parks idle pages, which
    /// on a 16 GB Mac is what it does to the owner's other apps whenever anything allocates.
    public var swapInMB: Double?
    public var memCompressedMB: Double
    public var memWiredMB: Double
    public var footprintMB: Double        // our own phys_footprint
    public var mlxActiveMB: Double
    public var mlxPeakMB: Double
    public var uptimeSeconds: Double
    /// Cumulative system CPU ticks (user, system, idle, nice) - a DIFFERENCE of two snapshots is
    /// what yields a busy percentage; the absolute value is meaningless on its own.
    public var cpuTicks: [UInt64]
    /// Our own cumulative CPU seconds (getrusage user + sys), same differencing rule.
    public var ownCPUSeconds: Double
    public var wallClock: Double          // CFAbsoluteTime-equivalent, for the difference denominator
}

/// Facts that cannot change during a run.
public struct SystemStatics: Sendable, Codable {
    public var chip: String
    public var hwModel: String
    public var cpuPCores: Int
    public var cpuECores: Int
    public var cpuPhysical: Int
    public var cpuLogical: Int
    public var perfLevels: Int
    public var gpuCores: Int?
    public var memoryBytes: Int
    public var recommendedWorkingSetBytes: Int?
    public var unifiedMemory: Bool
    public var osVersion: String
    public var osBuild: String
    public var diskFreeBytes: Int?
    public var diskInternal: Bool?
    public var diskFileSystem: String?
}

public enum SystemProbe {

    // MARK: - Statics

    public static func statics() -> SystemStatics {
        let dev = MTLCreateSystemDefaultDevice()
        return SystemStatics(
            chip: sysctlString("machdep.cpu.brand_string") ?? "Unknown",
            hwModel: sysctlString("hw.model") ?? "Unknown",
            // perflevel0 is the PERFORMANCE cluster and perflevel1 the efficiency one on every
            // shipped Apple-silicon part; a single-cluster part reports nperflevels == 1 and no
            // perflevel1, which reads back as 0 E cores rather than a wrong number.
            cpuPCores: sysctlInt("hw.perflevel0.logicalcpu") ?? 0,
            cpuECores: sysctlInt("hw.perflevel1.logicalcpu") ?? 0,
            cpuPhysical: sysctlInt("hw.physicalcpu") ?? 0,
            cpuLogical: sysctlInt("hw.logicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount,
            perfLevels: sysctlInt("hw.nperflevels") ?? 1,
            gpuCores: gpuCoreCount(),
            memoryBytes: Int(ProcessInfo.processInfo.physicalMemory),
            recommendedWorkingSetBytes: dev.map { Int($0.recommendedMaxWorkingSetSize) },
            unifiedMemory: dev?.hasUnifiedMemory ?? true,
            osVersion: {
                let v = ProcessInfo.processInfo.operatingSystemVersion
                return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            }(),
            // The BUILD, not the marketing version: two machines both saying "26.1" can be on
            // different kernels/Metal drivers, and that shows up in these numbers.
            osBuild: sysctlString("kern.osversion") ?? "unknown",
            diskFreeBytes: bootVolumeFreeBytes(),
            diskInternal: bootVolumeInternal(),
            diskFileSystem: bootVolumeFileSystem()
        )
    }

    // MARK: - Sampled

    public static func snapshot() -> SystemSnapshot {
        let (source, pct, charging) = powerSource()
        let vm = vmStats()
        let pageSize = Double(vmPageSize())
        return SystemSnapshot(
            thermal: thermalName(ProcessInfo.processInfo.thermalState),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            powerSource: source,
            batteryPercent: pct,
            batteryCharging: charging,
            loadAvg1m: loadAverage().0,
            loadAvg5m: loadAverage().1,
            loadAvg15m: loadAverage().2,
            swapUsedMB: swapUsedBytes().map { Double($0) / 1_048_576 } ?? -1,
            memFreeMB: vm.map { Double($0.free_count &+ $0.external_page_count &+ $0.purgeable_count) * pageSize / 1_048_576 } ?? -1,
            memPressureLevel: sysctlInt("kern.memorystatus_vm_pressure_level") ?? -1,
            swapInMB: vm.map { Double($0.swapins) * pageSize / 1_048_576 },
            memCompressedMB: vm.map { Double($0.compressor_page_count) * pageSize / 1_048_576 } ?? -1,
            memWiredMB: vm.map { Double($0.wire_count) * pageSize / 1_048_576 } ?? -1,
            footprintMB: Double(footprintBytes()) / 1_048_576,
            mlxActiveMB: Double(MLX.Memory.activeMemory) / 1_048_576,
            mlxPeakMB: Double(MLX.Memory.peakMemory) / 1_048_576,
            uptimeSeconds: uptimeSeconds(),
            cpuTicks: cpuTicks(),
            ownCPUSeconds: ownCPUSeconds(),
            wallClock: Date().timeIntervalSince1970
        )
    }

    /// A light reading for an arm's scope: system CPU ticks, this process's CPU seconds, the wall
    /// clock and every GPU client's time. Differenced like the snapshot's fields.
    public struct LoadSample: Sendable {
        let ticks: [UInt64]
        let ownCPUSeconds: Double
        let wall: Double
        let gpu: [UInt64: (pid: Int32, ns: UInt64)]
    }
    public static func loadSample() -> LoadSample {
        LoadSample(ticks: cpuTicks(), ownCPUSeconds: ownCPUSeconds(), wall: Date().timeIntervalSince1970,
                   gpu: gpuClientTimes())
    }

    /// System-wide CPU busy percent between two snapshots, and our own share of it in CORES.
    /// `contended` means somebody ELSE was using more than a fifth of the machine while we measured.
    public static func busy(from a: SystemSnapshot, to b: SystemSnapshot)
        -> (systemBusyPct: Double, ownCores: Double, contended: Bool) {
        guard a.cpuTicks.count == 4, b.cpuTicks.count == 4 else { return (-1, -1, false) }
        var total: Double = 0, idle: Double = 0
        for i in 0 ..< 4 {
            let d = Double(b.cpuTicks[i] &- a.cpuTicks[i])
            total += d
            if i == 2 { idle += d }          // CPU_STATE_IDLE
        }
        guard total > 0 else { return (-1, -1, false) }
        let busyPct = 100.0 * (total - idle) / total
        let wall = max(0.001, b.wallClock - a.wallClock)
        let cores = max(0, b.ownCPUSeconds - a.ownCPUSeconds) / wall
        let logical = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        let ownPct = 100.0 * cores / logical
        return (busyPct, cores, busyPct - ownPct > 20)
    }

    /// Count of OTHER processes over 20% of one core, measured across a short window. Names are
    /// deliberately not collected: the export is pasted into a chat. Returns -1 when the kernel
    /// refuses (processes owned by other users are not readable without extra entitlements, so this
    /// is a lower bound by construction).
    public static func processesOver20Percent(window: TimeInterval = 0.30) -> Int {
        guard let first = pidCPUSeconds() else { return -1 }
        Thread.sleep(forTimeInterval: window)
        guard let second = pidCPUSeconds() else { return -1 }
        let me = getpid()
        var n = 0
        for (pid, t1) in second where pid != me {
            guard let t0 = first[pid] else { continue }
            if (t1 - t0) / window > 0.20 { n += 1 }
        }
        return n
    }

    // MARK: - Primitives

    /// The footprint, and the file pages this process has mapped and in memory, which are not part of it.
    public static func memorySplit() -> (footprint: Int, mapped: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? (Int(info.phys_footprint), Int(info.external)) : (0, 0)
    }

    public static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    public static func swapUsedBytes() -> Int? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return Int(usage.xsu_used)
    }

    public static func thermalName(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    public static func loadAverage() -> (Double, Double, Double) {
        var a = [Double](repeating: 0, count: 3)
        guard getloadavg(&a, 3) == 3 else { return (-1, -1, -1) }
        return (a[0], a[1], a[2])
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.size
        if sysctlbyname(name, &v, &size, nil, 0) == 0, size == MemoryLayout<Int64>.size { return Int(v) }
        var v32: Int32 = 0
        var size32 = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &v32, &size32, nil, 0) == 0 else { return nil }
        return Int(v32)
    }

    private static func vmPageSize() -> Int {
        var s: UInt = 0
        return host_page_size(mach_host_self(), &s) == KERN_SUCCESS ? Int(s) : 16384
    }

    private static func vmStats() -> vm_statistics64_data_t? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? stats : nil
    }

    private static func cpuTicks() -> [UInt64] {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return [] }
        return [UInt64(info.cpu_ticks.0), UInt64(info.cpu_ticks.1), UInt64(info.cpu_ticks.2), UInt64(info.cpu_ticks.3)]
    }

    private static func ownCPUSeconds() -> Double {
        var r = rusage()
        guard getrusage(RUSAGE_SELF, &r) == 0 else { return 0 }
        func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return secs(r.ru_utime) + secs(r.ru_stime)
    }

    private static func uptimeSeconds() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0, tv.tv_sec > 0 else { return -1 }
        return Date().timeIntervalSince1970 - Double(tv.tv_sec)
    }

    /// Per-pid cumulative CPU seconds. Processes we cannot read are simply absent from the map.
    private static func pidCPUSeconds() -> [pid_t: Double]? {
        let cap = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0))
        guard cap > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: cap / MemoryLayout<pid_t>.size + 32)
        let bytes = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buf.baseAddress, Int32(buf.count * MemoryLayout<pid_t>.size))
        }
        guard bytes > 0 else { return nil }
        var out: [pid_t: Double] = [:]
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where pid > 0 {
            var info = rusage_info_v2()
            let rc = withUnsafeMutablePointer(to: &info) { p -> Int32 in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard rc == 0 else { continue }
            out[pid] = Double(info.ri_user_time &+ info.ri_system_time) / 1e9
        }
        return out.isEmpty ? nil : out
    }

    /// Cumulative GPU time of every Metal client on the machine, nanoseconds, keyed by the client's
    /// registry entry id, with the pid that opened it. The same accounting Activity Monitor's GPU
    /// column reads (AGXDeviceUserClient "AppUsage", "accumulatedGPUTime"); no entitlement or root
    /// needed. A DIFFERENCE of two readings is GPU time spent between them.
    public static func gpuClientTimes() -> [UInt64: (pid: Int32, ns: UInt64)] {
        // The clients hang under the accelerator in the service plane; they are not matchable as
        // services of their own (IOServiceMatching("AGXDeviceUserClient") finds none), so they are
        // reached by walking the accelerator's children.
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else {
            return [:]
        }
        defer { IOObjectRelease(accelerators) }
        var out: [UInt64: (pid: Int32, ns: UInt64)] = [:]
        // Each object is released before the iterator advances: a `defer` in the loop body would run
        // after the reassignment and release the NEXT object before its properties were read.
        var accelerator = IOIteratorNext(accelerators)
        while accelerator != 0 {
            var children: io_iterator_t = 0
            if IORegistryEntryCreateIterator(accelerator, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &children) == KERN_SUCCESS {
                var client = IOIteratorNext(children)
                while client != 0 {
                    if let usage = IORegistryEntryCreateCFProperty(client, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? [[String: Any]] {
                        var entry: UInt64 = 0
                        IORegistryEntryGetRegistryEntryID(client, &entry)
                        let creator = IORegistryEntryCreateCFProperty(client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                            .takeRetainedValue() as? String
                        // "pid 174, WindowServer": only the number is kept, never the name (the export is pasted).
                        let pid = creator.flatMap { s -> Int32? in
                            guard s.hasPrefix("pid "), let comma = s.firstIndex(of: ",") else { return nil }
                            return Int32(s[s.index(s.startIndex, offsetBy: 4) ..< comma])
                        } ?? -1
                        let ns = usage.reduce(UInt64(0)) { $0 &+ ((($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value) ?? 0) }
                        out[entry] = (pid, ns)
                    }
                    IOObjectRelease(client)
                    client = IOIteratorNext(children)
                }
                IOObjectRelease(children)
            }
            IOObjectRelease(accelerator)
            accelerator = IOIteratorNext(accelerators)
        }
        return out
    }

    /// GPU time spent between two `gpuClientTimes` readings, split into this process and everyone
    /// else. A client that appeared in between counts from zero; one that went away is lost, so the
    /// others' share is a lower bound.
    public static func gpuTimeSplit(from a: [UInt64: (pid: Int32, ns: UInt64)],
                                    to b: [UInt64: (pid: Int32, ns: UInt64)]) -> (ownNs: UInt64, othersNs: UInt64) {
        let me = getpid()
        var own: UInt64 = 0, others: UInt64 = 0
        for (entry, now) in b {
            let before = a[entry]?.ns ?? 0
            let d = now.ns >= before ? now.ns - before : 0
            if now.pid == me { own &+= d } else { others &+= d }
        }
        return (own, others)
    }

    /// The GPU's own utilization right now, all clients together ("Device Utilization %" in the
    /// accelerator's PerformanceStatistics). nil where the driver does not publish it.
    public static func gpuUtilizationPercent() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any]
            IOObjectRelease(service)
            if let u = (stats?["Device Utilization %"] as? NSNumber)?.doubleValue { return u }
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    /// GPU core count, resolved once. The store reads this to place the bf16/int4 crossover, which
    /// is on the base-build path, so it must not re-walk the IORegistry each time.
    nonisolated(unsafe) private static let cachedGPUCores: Int? = gpuCoreCount()
    public static func gpuCores() -> Int? { cachedGPUCores }

    /// GPU core count from the IORegistry. The app is unsandboxed, so no entitlement is needed, and
    /// this costs microseconds - `system_profiler` costs about a second and is never worth it here.
    private static func gpuCoreCount() -> Int? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let n = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
            IOObjectRelease(service)
            if let n { return n }
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    /// "ac" / "battery" / "unknown", plus percent and charging when a battery exists. A desktop
    /// reports no power sources at all, which is AC.
    private static func powerSource() -> (String, Int?, Bool?) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return ("unknown", nil, nil) }
        if list.isEmpty { return ("ac", nil, nil) }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            let state = d[kIOPSPowerSourceStateKey as String] as? String
            let cur = d[kIOPSCurrentCapacityKey as String] as? Int
            let mx = d[kIOPSMaxCapacityKey as String] as? Int
            let charging = d[kIOPSIsChargingKey as String] as? Bool
            let pct: Int? = (cur != nil && (mx ?? 0) > 0) ? Int(100.0 * Double(cur!) / Double(mx!)) : cur
            return (state == (kIOPSBatteryPowerValue as String) ? "battery" : "ac", pct, charging)
        }
        return ("unknown", nil, nil)
    }

    private static func bootVolumeFreeBytes() -> Int? {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage.map { Int($0) }
    }

    private static func bootVolumeInternal() -> Bool? {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeIsInternalKey])
        return v?.volumeIsInternal
    }

    private static func bootVolumeFileSystem() -> String? {
        var s = statfs()
        guard statfs("/", &s) == 0 else { return nil }
        return withUnsafeBytes(of: &s.f_fstypename) { raw -> String? in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return nil }
            return String(cString: base)
        }
    }
}
