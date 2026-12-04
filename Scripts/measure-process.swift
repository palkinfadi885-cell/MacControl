import Darwin
import Foundation

func usage(of pid: Int32) throws -> rusage_info_v4 {
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return usage
}

guard CommandLine.arguments.count == 3,
      let pid = Int32(CommandLine.arguments[1]), pid > 0,
      let seconds = Double(CommandLine.arguments[2]), seconds.isFinite, seconds > 0 else {
    fputs("Usage: measure-process PID SECONDS\n", stderr)
    exit(64)
}

do {
    let start = ProcessInfo.processInfo.systemUptime
    let initial = try usage(of: pid)
    Thread.sleep(forTimeInterval: seconds)
    let final = try usage(of: pid)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    let cpuTicks = (final.ri_user_time - initial.ri_user_time) +
                   (final.ri_system_time - initial.ri_system_time)
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
    }
    let cpuNanos = Double(cpuTicks) * Double(timebase.numer) / Double(timebase.denom)
    let packageWakeups = final.ri_pkg_idle_wkups - initial.ri_pkg_idle_wkups
    let interruptWakeups = final.ri_interrupt_wkups - initial.ri_interrupt_wkups
    let mib = 1024.0 * 1024.0
    print(String(format: "Elapsed: %.2f s", elapsed))
    print(String(format: "CPU: %.4f%% (relative to one core)", cpuNanos / 1e9 / elapsed * 100))
    print(String(format: "Physical footprint: %.2f → %.2f MiB (lifetime peak %.2f MiB)",
                 Double(initial.ri_phys_footprint) / mib, Double(final.ri_phys_footprint) / mib,
                 Double(final.ri_lifetime_max_phys_footprint) / mib))
    print(String(format: "Package idle wakeups: %llu (%.3f/s); interrupt wakeups: %llu (%.3f/s)",
                 packageWakeups, Double(packageWakeups) / elapsed,
                 interruptWakeups, Double(interruptWakeups) / elapsed))
} catch {
    fputs("Unable to sample process \(pid): \(error.localizedDescription)\n", stderr)
    exit(1)
}
