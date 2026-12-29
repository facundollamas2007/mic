import Darwin

/// What this process has used since it started, as counted by the kernel.
///
/// Battery percentages move in steps of five and include the whole phone, so they cannot tell what the
/// recorder costs. This can, except for the microphone hardware itself, which nobody reports.
public struct ProcessPower: Equatable, Sendable {
  public var cpuSeconds: Double
  /// Times the processor left idle because of this process.
  public var wakeups: Double
  /// Energy used by the processor.
  public var joules: Double

  public static func current() -> ProcessPower? {
    var info = task_power_info_v2_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
      }
    }
    var usage = rusage()
    guard status == KERN_SUCCESS, getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
    func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
    return ProcessPower(
      cpuSeconds: seconds(usage.ru_utime) + seconds(usage.ru_stime),
      wakeups: Double(info.cpu_energy.task_interrupt_wakeups), joules: Double(info.task_energy) / 1_000_000_000)
  }

  public static func - (later: ProcessPower, earlier: ProcessPower) -> ProcessPower {
    ProcessPower(
      cpuSeconds: later.cpuSeconds - earlier.cpuSeconds, wakeups: later.wakeups - earlier.wakeups,
      joules: later.joules - earlier.joules)
  }
}
