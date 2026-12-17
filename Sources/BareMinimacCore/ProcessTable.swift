import Darwin
import Foundation

/// A process as reported by the kernel process table.
public struct RawProcess: Sendable, Hashable {
    public let pid: pid_t
    public let ppid: pid_t
    /// Real uid; determines whether we may signal the process without privileges.
    public let realUID: uid_t
    public let effectiveUID: uid_t
    public let comm: String
    /// Process start time in microseconds since the epoch. Together with the pid this
    /// identifies a process instance, guarding against pid reuse.
    public let startMicros: UInt64
    public let isZombie: Bool
}

public enum ProcessTable {
    /// All processes visible to the caller (on macOS that is every process).
    public static func all() -> [RawProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<8 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return [] }
            size += size / 4 // headroom: processes can appear between the two calls
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
            var actual = buffer.count * stride
            let rc = buffer.withUnsafeMutableBytes { raw in
                sysctl(&mib, UInt32(mib.count), raw.baseAddress, &actual, nil, 0)
            }
            if rc == 0 {
                return buffer.prefix(actual / stride).map(convert)
            }
            if errno != ENOMEM { return [] }
        }
        return []
    }

    /// Current kernel record for one pid, or nil if it no longer exists.
    public static func lookup(_ pid: pid_t) -> RawProcess? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let record = convert(info)
        return record.pid == pid ? record : nil
    }

    /// True when `pid` still refers to the same process instance that was observed earlier.
    public static func isSameInstance(_ pid: pid_t, startMicros: UInt64) -> Bool {
        guard let current = lookup(pid), !current.isZombie else { return false }
        return current.startMicros == startMicros
    }

    public static func executablePath(_ pid: pid_t) -> String? {
        let capacity = 4 * Int(MAXPATHLEN) // PROC_PIDPATHINFO_MAXSIZE
        var buffer = [CChar](repeating: 0, count: capacity)
        let length = proc_pidpath(pid, &buffer, UInt32(capacity))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Physical footprint (what Activity Monitor calls "Memory") and total CPU time in nanoseconds.
    /// Only available for processes owned by the caller unless running as root.
    public static func usage(_ pid: pid_t) -> (footprint: UInt64, cpuNanos: UInt64)? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard rc == 0 else { return nil }
        let ticks = info.ri_user_time &+ info.ri_system_time
        return (info.ri_phys_footprint, MachTime.nanoseconds(fromTicks: ticks))
    }

    private static func convert(_ kp: kinfo_proc) -> RawProcess {
        var proc = kp.kp_proc
        let comm = withUnsafeBytes(of: &proc.p_comm) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let start = proc.p_un.__p_starttime
        let micros = UInt64(max(0, start.tv_sec)) * 1_000_000 + UInt64(max(0, start.tv_usec))
        return RawProcess(
            pid: proc.p_pid,
            ppid: kp.kp_eproc.e_ppid,
            realUID: kp.kp_eproc.e_pcred.p_ruid,
            effectiveUID: kp.kp_eproc.e_ucred.cr_uid,
            comm: comm,
            startMicros: micros,
            isZombie: proc.p_stat == SZOMB
        )
    }
}

/// rusage CPU times are reported in Mach absolute-time ticks on Apple silicon.
enum MachTime {
    static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nanoseconds(fromTicks ticks: UInt64) -> UInt64 {
        let base = timebase
        guard base.denom != 0 else { return ticks }
        return ticks.multipliedFullWidth(by: UInt64(base.numer)).high == 0
            ? ticks * UInt64(base.numer) / UInt64(base.denom)
            : UInt64(Double(ticks) * Double(base.numer) / Double(base.denom))
    }
}
