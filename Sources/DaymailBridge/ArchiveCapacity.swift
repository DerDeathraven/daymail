import Darwin
import Foundation

enum ArchiveCapacity: Equatable, Sendable {
  case available
  case paused(String)

  static func assess(idleFraction: Double?, thermal: ProcessInfo.ThermalState, lowPower: Bool) -> Self {
    if lowPower { return .paused("Paused in Low Power Mode.") }
    guard thermal == .nominal || thermal == .fair else { return .paused("Paused while the Mac cools down.") }
    guard let idleFraction, idleFraction.isFinite else { return .paused("Waiting for a CPU sample.") }
    return idleFraction >= 0.40 ? .available : .paused("Paused while the CPU is busy.")
  }

  static func measure() async -> Self {
    let system = ProcessInfo.processInfo
    let power = assess(idleFraction: 1, thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled)
    guard power == .available else { return power }
    let before = cpuTicks()
    do { try await Task.sleep(for: .milliseconds(500)) } catch { return .paused("Paused.") }
    let idle = before.flatMap { first in cpuTicks().flatMap { idleFraction(from: first, to: $0) } }
    return assess(idleFraction: idle, thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled)
  }

  // Mach's cumulative system-wide counters wrap at 32 bits. Subtract each state before adding.
  struct Ticks {
    let user, system, idle, nice: UInt32
  }

  static func idleFraction(from first: Ticks, to last: Ticks) -> Double? {
    let idle = Double(last.idle &- first.idle)
    let total = idle + Double(last.user &- first.user) + Double(last.system &- first.system)
      + Double(last.nice &- first.nice)
    return total > 0 ? idle / total : nil
  }

  private static func cpuTicks() -> Ticks? {
    var info = host_cpu_load_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let capacity = Int(count)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard status == KERN_SUCCESS, count == capacity else { return nil }
    return Ticks(user: info.cpu_ticks.0, system: info.cpu_ticks.1, idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
  }
}
