import Foundation
import UIKit

/// The public/self-process half of `device_info.system`.
///
/// Kept separate from the XCTest handler so the CoreDevice engine can report
/// the same health fields without touching XCUITest.
enum SystemMetrics {
    static func snapshot() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        let process = ProcessInfo.processInfo

        let thermal: String
        switch process.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        out["thermal_state"] = .string(thermal)
        out["low_power_mode"] = .bool(process.isLowPowerModeEnabled)
        out["total_memory_mb"] = .int(Int(process.physicalMemory / 1024 / 1024))
        out["processor_count"] = .int(process.activeProcessorCount)

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info>.size / MemoryLayout<integer_t>.size
        )
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            out["process_memory_mb"] = .int(Int(vmInfo.phys_footprint / 1024 / 1024))
        }

        var threads: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threads, &threadCount) == KERN_SUCCESS,
           let list = threads {
            var total = 0.0
            for index in 0..<Int(threadCount) {
                var info = thread_basic_info()
                var count = mach_msg_type_number_t(THREAD_INFO_MAX)
                let result = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        thread_info(list[index], thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                    }
                }
                if result == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 {
                    total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
                }
            }
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: list)),
                vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.size)
            )
            out["process_cpu_percent"] = .double((total * 10).rounded() / 10)
        }

        var vmStats = vm_statistics64_data_t()
        var statCount = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let statResult = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(statCount)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &statCount)
            }
        }
        if statResult == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            out["system_free_memory_mb"] = .int(
                Int(UInt64(vmStats.free_count) * page / 1024 / 1024)
            )
        }

        out.merge(diskMetrics()) { current, _ in current }
        out.merge(batteryMetrics()) { current, _ in current }
        return out
    }

    private static func diskMetrics() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return out }
        let mb = { (bytes: Int64) in Int(bytes / 1024 / 1024) }
        if let total = values.volumeTotalCapacity {
            out["disk_total_mb"] = .int(mb(Int64(total)))
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            out["disk_free_mb"] = .int(mb(important))
        }
        if let available = values.volumeAvailableCapacity {
            out["disk_available_now_mb"] = .int(mb(Int64(available)))
        }
        if let total = values.volumeTotalCapacity, total > 0,
           let important = values.volumeAvailableCapacityForImportantUsage {
            out["disk_used_percent"] = .double(
                ((1 - Double(important) / Double(total)) * 1000).rounded() / 10
            )
        }
        return out
    }

    private static func batteryMetrics() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        if level >= 0 {
            out["battery_percent"] = .int(Int((level * 100).rounded()))
        }
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        case .unknown: state = "unknown"
        @unknown default: state = "unknown"
        }
        if device.batteryState != .unknown { out["battery_state"] = .string(state) }
        return out
    }
}
