import Foundation

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_host_low_power_mode_read)
public func readHostLowPowerMode() -> UInt8 {
    ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
}

@c(rasm_cf_number_create_uint64)
public func createCFNumberUInt64(_ value: UInt64) -> UnsafeMutableRawPointer {
    unsafe Unmanaged.passRetained(NSNumber(value: value) as CFNumber).toOpaque()
}
