import os

// --- [MODELS] --------------------------------------------------------------------------

private final class LogHandle: Sendable {
    let osLog: OSLog
    let logger: Logger

    init(subsystem: String, category: String) {
        let log = OSLog(subsystem: subsystem, category: category)
        self.osLog = log
        self.logger = Logger(log)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private extension OSLogType {
    init?(severity: UInt8) {
        switch severity {
            case 0: self = .debug
            case 1: self = .info
            case 2: self = .default
            case 3: self = .error
            case 4: self = .fault
            default: return nil
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_log_open)
public func openLog(_ subsystem: UnsafePointer<CChar>, _ category: UnsafePointer<CChar>) -> OpaquePointer? {
    guard let subsystemName = unsafe String(validatingCString: subsystem), let categoryName = unsafe String(validatingCString: category) else {
        return nil
    }
    return unsafe OpaquePointer(Unmanaged.passRetained(LogHandle(subsystem: subsystemName, category: categoryName)).toOpaque())
}

@c(rasm_log_enabled)
public func isLogEnabled(_ log: OpaquePointer, _ severity: UInt8) -> UInt8 {
    guard let type = OSLogType(severity: severity) else { return 0 }
    let handle = unsafe Unmanaged<LogHandle>.fromOpaque(UnsafeRawPointer(log)).takeUnretainedValue()
    return handle.osLog.isEnabled(type: type) ? 1 : 0
}

@c(rasm_log_write)
public func writeLog(_ log: OpaquePointer, _ severity: UInt8, _ message: UnsafePointer<CChar>) {
    guard let type = OSLogType(severity: severity) else { return }
    let handle = unsafe Unmanaged<LogHandle>.fromOpaque(UnsafeRawPointer(log)).takeUnretainedValue()
    let text = unsafe String(cString: message)
    handle.logger.log(level: type, "\(text, privacy: .public)")
}

@c(rasm_log_close)
public func closeLog(_ log: OpaquePointer?) {
    guard let pointer = unsafe log else { return }
    unsafe Unmanaged<LogHandle>.fromOpaque(UnsafeRawPointer(pointer)).release()
}
