import Darwin
import Foundation

/// A lightweight snapshot of one process from the kernel's process table.
struct ProcSnapshot {
    let pid: pid_t
    let ppid: pid_t
    let comm: String
    let startTime: Date
    /// Frozen by SIGSTOP or Ctrl-Z.
    var isStopped = false
}

/// Launch details for a process, read from `KERN_PROCARGS2`.
struct ProcArgs {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
}

/// Memory footprint and cumulative CPU time for a process.
struct ProcUsage {
    let footprint: UInt64
    let cpuNanoseconds: UInt64
}

/// Physical memory and how much of it is in use, as Activity Monitor counts it.
struct SystemMemory: Equatable {
    let total: UInt64
    let used: UInt64
    var free: UInt64 { total > used ? total - used : 0 }
}

/// Whole-Mac CPU usage, as a share of all cores, from the change in the
/// kernel's CPU tick counters between samples. Use from one serial queue.
final class SystemCPUSampler: @unchecked Sendable {
    private var previous: (busy: UInt64, total: UInt64)?

    func sample() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = info.cpu_ticks // user, system, idle, nice
        let busy = UInt64(ticks.0) + UInt64(ticks.1) + UInt64(ticks.3)
        let total = busy + UInt64(ticks.2)
        defer { previous = (busy, total) }
        guard let previous, total > previous.total, busy >= previous.busy else { return nil }
        return Double(busy - previous.busy) / Double(total - previous.total) * 100
    }
}

/// Thin wrappers over libproc and sysctl. Everything here works for processes
/// owned by the current user without any special entitlements.
enum ProcessInspector {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(info.denom, 1)))
    }()

    private static let argMax: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &value, &size, nil, 0) == 0, value > 0 else { return 262_144 }
        return Int(value)
    }()

    static func allProcesses() -> [pid_t: ProcSnapshot] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [:] }
        var capacity = max(Int(estimate) + 128, 256)
        var pids: [pid_t] = []
        var count: Int32 = 0
        for _ in 0..<3 {
            pids = [pid_t](repeating: 0, count: capacity)
            count = pids.withUnsafeMutableBytes { buffer in
                proc_listallpids(buffer.baseAddress, Int32(buffer.count))
            }
            if count <= 0 { return [:] }
            if Int(count) < capacity { break }
            capacity *= 2
        }

        var result: [pid_t: ProcSnapshot] = [:]
        result.reserveCapacity(Int(count))
        for pid in pids.prefix(Int(count)) where pid > 0 {
            if let snapshot = snapshot(pid) {
                result[pid] = snapshot
            }
        }
        return result
    }

    static func snapshot(_ pid: pid_t) -> ProcSnapshot? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        guard info.pbi_status != SZOMB else { return nil }
        let comm = string(fromTuple: info.pbi_comm)
        let start = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
        return ProcSnapshot(pid: pid, ppid: pid_t(info.pbi_ppid), comm: comm, startTime: start, isStopped: info.pbi_status == SSTOP)
    }

    static func usage(_ pid: pid_t) -> ProcUsage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        let ticks = info.ri_user_time &+ info.ri_system_time
        let product = ticks.multipliedFullWidth(by: timebase.numer)
        let nanoseconds = timebase.denom.dividingFullWidth(product).quotient
        return ProcUsage(footprint: info.ri_phys_footprint, cpuNanoseconds: nanoseconds)
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    static func currentDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = string(fromTuple: info.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    static func arguments(_ pid: pid_t) -> ProcArgs? {
        var buffer = [UInt8](repeating: 0, count: argMax)
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = argMax
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size

        func readString() -> String? {
            guard index < size else { return nil }
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            let value = String(decoding: buffer[start..<index], as: UTF8.self)
            index += 1
            return value
        }

        guard let executable = readString() else { return nil }
        while index < size, buffer[index] == 0 { index += 1 }

        var args: [String] = []
        for _ in 0..<max(argc, 0) {
            guard let arg = readString() else { break }
            args.append(arg)
        }

        var env: [String: String] = [:]
        while let entry = readString(), !entry.isEmpty {
            if let equals = entry.firstIndex(of: "=") {
                env[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
            }
        }
        return ProcArgs(executablePath: executable, arguments: args, environment: env)
    }

    /// "Memory Used" in Activity Monitor: app memory (anonymous pages that
    /// aren't purgeable) + wired + compressed.
    static func systemMemory() -> SystemMemory {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return SystemMemory(total: total, used: 0) }
        let page = UInt64(vm_kernel_page_size)
        let anonymous = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        let appPages = anonymous > purgeable ? anonymous - purgeable : 0
        let used = (appPages + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return SystemMemory(total: total, used: min(used, total))
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func string<T>(fromTuple tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let end = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw[..<end], as: UTF8.self)
        }
    }
}
