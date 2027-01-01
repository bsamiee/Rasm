public import CoreFoundation
internal import Darwin
public import DarwinExportsABI
internal import Foundation
internal import notify
public import os

// --- [TYPES] ---------------------------------------------------------------------------

private final class PowerObservation: Sendable {
    private let token: NotificationCenter.ObservationToken

    init(notification: String) { token = NotificationCenter.default.addObserver(of: ProcessInfo.processInfo, for: .powerStateDidChange) { _ in unsafe post(notification) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OpaquePointer {
    init(retaining owner: some AnyObject & Sendable) { unsafe self.init(Unmanaged.passRetained(owner).toOpaque()) }

    func unmanaged<Owner: AnyObject & Sendable>(as _: Owner.Type) -> Unmanaged<Owner> { unsafe Unmanaged.fromOpaque(UnsafeRawPointer(self)) }
}

private func post(_ name: UnsafePointer<CChar>) {
    switch unsafe notify_post(name) {
    case UInt32(NOTIFY_STATUS_OK): ()
    case let status: Logger().error("notify_post failed with status \(status)")
    }
}

@c(darwin_notify_relay) @implementation public func relayNotification(_ context: UnsafeMutableRawPointer?) {
    switch unsafe context {
    case let name?: unsafe post(name.assumingMemoryBound(to: CChar.self))
    case nil: ()
    }
}

@c(darwin_low_power_mode_read) @implementation public func readLowPowerMode() -> Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

@c(darwin_low_power_mode_observe) @implementation public func observeLowPowerMode(notification: UnsafePointer<CChar>) -> OpaquePointer? {
    switch unsafe String(validatingCString: notification) {
    case let name? where !name.isEmpty: unsafe OpaquePointer(retaining: PowerObservation(notification: name))
    default: nil
    }
}

@c(darwin_low_power_mode_stop) @implementation public func stopLowPowerModeObservation(_ observation: OpaquePointer?) { unsafe observation?.unmanaged(as: PowerObservation.self).release() }

@c(darwin_cf_number_create_uint64) @implementation public func createNumber(_ value: UInt64) -> CFNumber { NSNumber(value: value) }

@c(darwin_cf_number_read_integer) @implementation public func readInteger(_ number: CFNumber, bits: UnsafeMutablePointer<UInt64>) -> IntegerRepresentation {
    let integer: (IntegerRepresentation, UInt64)? =
        switch number as NSNumber {
        case let value where CFGetTypeID(number) == CFNumberGetTypeID() && !CFNumberIsFloatType(number):
            Int64(exactly: value).map { (.signed, UInt64(bitPattern: $0)) } ?? UInt64(exactly: value).map { (.unsigned, $0) }
        default: nil
        }
    return integer.map { representation, pattern in
        unsafe bits.initialize(to: pattern)
        return representation
    } ?? .invalid
}

@c(darwin_unified_log_open) @implementation public func openUnifiedLog(subsystem: UnsafePointer<CChar>, category: UnsafePointer<CChar>) -> OpaquePointer? {
    unsafe String(validatingCString: subsystem).flatMap { subsystem in
        unsafe String(validatingCString: category).map { category in unsafe OpaquePointer(retaining: OSLog(subsystem: subsystem, category: category)) }
    }
}

@c(darwin_unified_log_is_enabled) @implementation public func isUnifiedLogEnabled(_ log: OpaquePointer, severity: OSLogType) -> Bool {
    unsafe withLog(log, severity: severity) { $0.isEnabled(type: severity) }
}

@c(darwin_unified_log_write) @implementation public func writeUnifiedLog(_ log: OpaquePointer, severity: OSLogType, message: UnsafePointer<CChar>, privacy: UnifiedLogPrivacy) -> Bool {
    func write(_ emit: (Logger, String) -> Void) -> Bool {
        unsafe withLog(log, severity: severity) { target in
            let bytes = unsafe RawSpan(_unsafeStart: message, count: strlen(message))
            switch try? UTF8Span(validating: .init(viewing: bytes)) {
            case nil: return false
            case let text? where target.isEnabled(type: severity): emit(Logger(target), String(copying: text))
            case .some: ()
            }
            return true
        }
    }

    return switch privacy {
    case .private: write { logger, text in logger.log(level: severity, "\(text, privacy: .private)") }
    case .public: write { logger, text in logger.log(level: severity, "\(text, privacy: .public)") }
    case .privateHash: write { logger, text in logger.log(level: severity, "\(text, privacy: .private(mask: .hash))") }
    case .sensitive: write { logger, text in logger.log(level: severity, "\(text, privacy: .sensitive)") }
    case .sensitiveHash: write { logger, text in logger.log(level: severity, "\(text, privacy: .sensitive(mask: .hash))") }
    @unknown default: false
    }
}

@c(darwin_unified_log_close) @implementation public func closeUnifiedLog(_ log: OpaquePointer?) { unsafe log?.unmanaged(as: OSLog.self).release() }

private func withLog(_ log: OpaquePointer, severity: OSLogType, _ operation: (OSLog) -> Bool) -> Bool {
    switch severity {
    case .debug, .info, .default, .error, .fault: operation(unsafe log.unmanaged(as: OSLog.self).takeUnretainedValue())
    default: false
    }
}
