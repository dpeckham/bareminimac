import Darwin
import Foundation

/// System-wide resource usage at a point in time (rates are averaged over a short window).
public struct ResourceSnapshot: Sendable, Codable, Hashable {
    public var timestamp: Date
    public var memoryTotal: UInt64
    /// App memory + wired + compressed, matching Activity Monitor's "Memory Used".
    public var memoryUsed: UInt64
    public var memoryApp: UInt64
    public var memoryWired: UInt64
    public var memoryCompressed: UInt64
    /// File-backed and purgeable memory the kernel can reclaim on demand.
    public var memoryCached: UInt64
    public var memoryFree: UInt64
    public var swapUsed: UInt64
    /// 1 = normal, 2 = warning, 4 = critical.
    public var memoryPressureLevel: Int
    /// 0…1 across all cores.
    public var cpuUsage: Double
    public var loadAverage1m: Double
    public var networkInBytesPerSecond: Double
    public var networkOutBytesPerSecond: Double
    public var processCount: Int
    public var nonSystemProcessCount: Int

    public var memoryAvailable: UInt64 { memoryTotal > memoryUsed ? memoryTotal - memoryUsed : 0 }

    public var pressureDescription: String {
        switch memoryPressureLevel {
        case 4: "Critical"
        case 2: "Warning"
        default: "Normal"
        }
    }
}

/// Raw counters captured at one instant; two of these make a rate.
struct CounterSample {
    var time: UInt64 // nanoseconds, monotonic
    var cpuTicks: (busy: UInt64, total: UInt64)
    var networkIn: UInt64
    var networkOut: UInt64
    var processCPU: [pid_t: (start: UInt64, cpuNanos: UInt64)]
}

public enum ResourceSampler {
    /// Per-process resource use measured during a sample window.
    public struct ProcessUsage: Sendable, Hashable {
        public var footprint: UInt64
        /// Percent of one core, like Activity Monitor (can exceed 100).
        public var cpuPercent: Double
    }

    /// Measures the system over `window` seconds. `classify` decides which processes count as non-system.
    public static func measure(
        window: Duration = .seconds(2),
        isNonSystem: @Sendable (RawProcess) -> Bool = { _ in false }
    ) async -> (snapshot: ResourceSnapshot, perProcess: [pid_t: ProcessUsage]) {
        let processes0 = ProcessTable.all()
        let first = sampleCounters(processes: processes0)
        try? await Task.sleep(for: window)
        let processes1 = ProcessTable.all()
        let second = sampleCounters(processes: processes1)

        let elapsed = Double(second.time - first.time) / 1e9
        let busy = Double(second.cpuTicks.busy &- first.cpuTicks.busy)
        let total = Double(second.cpuTicks.total &- first.cpuTicks.total)

        var perProcess: [pid_t: ProcessUsage] = [:]
        for process in processes1 where !process.isZombie {
            guard let usage = ProcessTable.usage(process.pid) else { continue }
            var cpuPercent = 0.0
            if let earlier = first.processCPU[process.pid], earlier.start == process.startMicros,
               let later = second.processCPU[process.pid], elapsed > 0 {
                cpuPercent = Double(later.cpuNanos &- earlier.cpuNanos) / 1e9 / elapsed * 100
            }
            perProcess[process.pid] = ProcessUsage(footprint: usage.footprint, cpuPercent: max(0, cpuPercent))
        }

        let memory = memoryStatistics()
        let live = processes1.filter { !$0.isZombie }
        let snapshot = ResourceSnapshot(
            timestamp: Date(),
            memoryTotal: memory.total,
            memoryUsed: memory.app + memory.wired + memory.compressed,
            memoryApp: memory.app,
            memoryWired: memory.wired,
            memoryCompressed: memory.compressed,
            memoryCached: memory.cached,
            memoryFree: memory.free,
            swapUsed: swapUsed(),
            memoryPressureLevel: Int(sysctlInt32("kern.memorystatus_vm_pressure_level") ?? 1),
            cpuUsage: total > 0 ? busy / total : 0,
            loadAverage1m: loadAverage(),
            networkInBytesPerSecond: elapsed > 0 ? Double(second.networkIn &- first.networkIn) / elapsed : 0,
            networkOutBytesPerSecond: elapsed > 0 ? Double(second.networkOut &- first.networkOut) / elapsed : 0,
            processCount: live.count,
            nonSystemProcessCount: live.filter(isNonSystem).count
        )
        return (snapshot, perProcess)
    }

    private static func sampleCounters(processes: [RawProcess]) -> CounterSample {
        var processCPU: [pid_t: (UInt64, UInt64)] = [:]
        for process in processes where !process.isZombie {
            if let usage = ProcessTable.usage(process.pid) {
                processCPU[process.pid] = (process.startMicros, usage.cpuNanos)
            }
        }
        let network = networkCounters()
        return CounterSample(
            time: clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
            cpuTicks: cpuTicks(),
            networkIn: network.in,
            networkOut: network.out,
            processCPU: processCPU
        )
    }

    // MARK: Memory

    struct MemoryStatistics { var total, app, wired, compressed, cached, free: UInt64 }

    static func memoryStatistics() -> MemoryStatistics {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        let rc = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let total = sysctlUInt64("hw.memsize") ?? 0
        guard rc == KERN_SUCCESS else {
            return MemoryStatistics(total: total, app: 0, wired: 0, compressed: 0, cached: 0, free: 0)
        }
        let page = UInt64(pageSize)
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        return MemoryStatistics(
            total: total,
            app: (internalPages > purgeable ? internalPages - purgeable : 0) * page,
            wired: UInt64(stats.wire_count) * page,
            compressed: UInt64(stats.compressor_page_count) * page,
            cached: (UInt64(stats.external_page_count) + purgeable) * page,
            free: UInt64(stats.free_count) * page
        )
    }

    static func swapUsed() -> UInt64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return 0 }
        return usage.xsu_used
    }

    // MARK: CPU

    static func cpuTicks() -> (busy: UInt64, total: UInt64) {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return (0, 0) }
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        return (user + system + nice, user + system + idle + nice)
    }

    static func loadAverage() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : 0
    }

    // MARK: Network

    /// Total bytes in/out across non-loopback interfaces, using 64-bit counters.
    static func networkCounters() -> (in: UInt64, out: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return (0, 0) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return (0, 0) }

        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let length = Int(header.ifm_msglen)
                guard length > 0 else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                    let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if message.ifm_flags & IFF_LOOPBACK == 0 {
                        totalIn &+= message.ifm_data.ifi_ibytes
                        totalOut &+= message.ifm_data.ifi_obytes
                    }
                }
                offset += length
            }
        }
        return (totalIn, totalOut)
    }

    // MARK: sysctl helpers

    static func sysctlUInt64(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    static func sysctlInt32(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }
}
