import Foundation
import os

// --- [TYPES] ---------------------------------------------------------------------------

private enum Severity: UInt8 {
    case debug, info, `default`, error, fault

    var type: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .default: .default
        case .error: .error
        case .fault: .fault
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func handle(_ log: OpaquePointer) -> Unmanaged<OSLog> { unsafe Unmanaged.fromOpaque(UnsafeRawPointer(log)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_host_low_power_mode_read) public func readHostLowPowerMode() -> UInt8 { ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0 }

@c(rasm_cf_number_create_uint64) public func createCFNumberUInt64(_ value: UInt64) -> UnsafeMutableRawPointer { unsafe Unmanaged.passRetained(NSNumber(value: value) as CFNumber).toOpaque() }

@c(rasm_log_open) public func openLog(_ subsystem: UnsafePointer<CChar>, _ category: UnsafePointer<CChar>) -> OpaquePointer? {
    switch unsafe (String(validatingCString: subsystem), String(validatingCString: category)) {
    case let (subsystem?, category?): unsafe OpaquePointer(Unmanaged.passRetained(OSLog(subsystem: subsystem, category: category)).toOpaque())
    case (nil, _), (_, nil): nil
    }
}

@c(rasm_log_enabled) public func isLogEnabled(_ log: OpaquePointer, _ severity: UInt8) -> UInt8 {
    Severity(rawValue: severity).map { level in unsafe handle(log).takeUnretainedValue().isEnabled(type: level.type) ? 1 : 0 } ?? 0
}

@c(rasm_log_write) public func writeLog(_ log: OpaquePointer, _ severity: UInt8, _ message: UnsafePointer<CChar>) {
    Severity(rawValue: severity).map { level in Logger(unsafe handle(log).takeUnretainedValue()).log(level: level.type, "\(unsafe String(cString: message), privacy: .public)") }
}

@c(rasm_log_close) public func closeLog(_ log: OpaquePointer?) { unsafe log.map { log in unsafe handle(log).release() } }
