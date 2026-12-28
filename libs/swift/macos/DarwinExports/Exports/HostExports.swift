public import CoreFoundation
public import DarwinExportsABI
internal import Foundation
internal import notify
public import os

// --- [TYPES] ---------------------------------------------------------------------------

private final class PowerObservation {
    private let token: NotificationCenter.ObservationToken

    init(notification: String) { token = NotificationCenter.default.addObserver(of: ProcessInfo.processInfo, for: .powerStateDidChange) { _ in _ = unsafe notify_post(notification) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func logReference(_ log: OpaquePointer) -> Unmanaged<OSLog> { unsafe Unmanaged.fromOpaque(UnsafeRawPointer(log)) }

private func isLogSeverity(_ severity: OSLogType) -> Bool {
    switch severity {
    case .debug, .info, .default, .error, .fault: true
    default: false
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@c(darwin_notify_relay) @implementation public func relayNotification(_ context: UnsafeMutableRawPointer?) {
    switch unsafe context {
    case let name?: _ = unsafe notify_post(name.assumingMemoryBound(to: CChar.self))
    case nil: ()
    }
}

@c(darwin_low_power_mode_read) @implementation public func readLowPowerMode() -> Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

@c(darwin_low_power_mode_observe) @implementation public func observeLowPowerMode(notification: UnsafePointer<CChar>) -> OpaquePointer? {
    switch unsafe String(validatingCString: notification) {
    case let name? where !name.isEmpty: unsafe OpaquePointer(Unmanaged.passRetained(PowerObservation(notification: name)).toOpaque())
    default: nil
    }
}

@c(darwin_low_power_mode_stop) @implementation public func stopLowPowerModeObservation(_ observation: OpaquePointer) {
    unsafe Unmanaged<PowerObservation>.fromOpaque(UnsafeRawPointer(observation)).release()
}

@c(darwin_cf_number_create_uint64) @implementation public func createNumber(_ value: UInt64) -> CFNumber { NSNumber(value: value) }

@c(darwin_cf_number_read_integer) @implementation public func readInteger(_ number: CFNumber, bits: UnsafeMutablePointer<UInt64>) -> IntegerRepresentation {
    let integer = CFNumberIsFloatType(number) ? nil : number as NSNumber
    return integer.map { value in
        let representation: IntegerRepresentation = value.compare(NSNumber(value: Int64.max)) == .orderedDescending ? .unsigned : .signed
        unsafe bits.initialize(to: representation == .unsigned ? value.uint64Value : UInt64(bitPattern: value.int64Value))
        return representation
    } ?? .invalid
}

@c(darwin_unified_log_open) @implementation public func openUnifiedLog(subsystem: UnsafePointer<CChar>, category: UnsafePointer<CChar>) -> OpaquePointer? {
    switch unsafe (String(validatingCString: subsystem), String(validatingCString: category)) {
    case (let subsystem?, let category?): unsafe OpaquePointer(Unmanaged.passRetained(OSLog(subsystem: subsystem, category: category)).toOpaque())
    case (nil, _), (_, nil): nil
    }
}

@c(darwin_unified_log_is_enabled) @implementation public func isUnifiedLogEnabled(_ log: OpaquePointer, severity: OSLogType) -> Bool {
    isLogSeverity(severity) && (unsafe logReference(log).takeUnretainedValue().isEnabled(type: severity))
}

@c(darwin_unified_log_write) @implementation public func writeUnifiedLog(_ log: OpaquePointer, severity: OSLogType, message: UnsafePointer<CChar>, privacy: UnifiedLogPrivacy) -> Bool {
    let logger = Logger(unsafe logReference(log).takeUnretainedValue())
    let text = unsafe String(validatingCString: message)
    switch (isLogSeverity(severity), text, privacy) {
    case (true, let text?, .private):
        logger.log(level: severity, "\(text, privacy: .private)")
        return true
    case (true, let text?, .public):
        logger.log(level: severity, "\(text, privacy: .public)")
        return true
    default: return false
    }
}

@c(darwin_unified_log_close) @implementation public func closeUnifiedLog(_ log: OpaquePointer?) {
    switch unsafe log {
    case let log?: unsafe logReference(log).release()
    case nil: ()
    }
}
