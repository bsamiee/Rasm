internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct ProcessSerial: Hashable, Sendable {
    @MemberwiseInit(.package) package struct FrontOptions: OptionSet, Hashable, Sendable {
        package static let allWindows = Self(rawValue: 1 << 8)
        package static let causedByUser = Self(rawValue: 1 << 9)
        package static let noWindows = Self(rawValue: 1 << 10)
        package static let dontUnhide = Self(rawValue: 1 << 11)

        package let rawValue: UInt32
    }

    package let number: UInt64

    private init(_ psn: ProcessSerialNumber) { number = UInt64(psn.highLongOfPSN) << UInt32.bitWidth | UInt64(psn.lowLongOfPSN) }

    private var psn: ProcessSerialNumber { ProcessSerialNumber(highLongOfPSN: UInt32(number >> UInt32.bitWidth), lowLongOfPSN: UInt32(truncatingIfNeeded: number)) }

    private func call(_ body: (UnsafePointer<ProcessSerialNumber>) -> CGError?) -> CGError { withUnsafePointer(to: psn) { psn in unsafe body(psn) } ?? .notImplemented }

    // --- [QUERIES]

    package static func of(_ process: pid_t) -> Self? {
        var psn = ProcessSerialNumber()
        return unsafe SLPSFindProcessByPID?(process, &psn) == true ? Self(psn) : nil
    }

    package static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        let parts: (UInt32?, UInt32?) = (ServerTransport.integer(userInfo?["NSApplicationProcessSerialNumberHigh"]), ServerTransport.integer(userInfo?["NSApplicationProcessSerialNumberLow"]))
        return switch parts {
        case (let high?, let low?): Self(ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low))
        case (nil, _), (_, nil): nil
        }
    }

    package static func front() throws(WindowServerError) -> Self? { try read { psn in unsafe SLPSGetFrontProcess?(&psn) } }

    package static func keyFocus() throws(WindowServerError) -> Self? {
        var flag: UInt8 = 0
        return try read { psn in unsafe SLPSGetKeyFocusProcess?(&psn, &flag) }
    }

    package static func frontProcess() throws(WindowServerError) -> pid_t? { try front()?.owner()?.process }
    package static func keyFocusProcess() throws(WindowServerError) -> pid_t? { try keyFocus()?.owner()?.process }

    package static func permittedFront() throws(WindowServerError) -> [Self] {
        switch unsafe (_LSCopyMetaApplicationInformationItem, _LSASNExtractHighAndLowParts, ls_permitted_front_asns_array_key()) {
        case (let copy?, let extract?, let key?):
            switch unsafe copy(kLSDefaultSessionID, key)?.takeRetainedValue() {
            case nil: return []
            case let listed as [AnyObject]:
                return try listed.map { entry throws(WindowServerError) in
                    var psn = ProcessSerialNumber()
                    try WindowServerError.require(unsafe extract(entry, &psn.highLongOfPSN, &psn.lowLongOfPSN).boolValue, .refused)
                    return Self(psn)
                }
            case _?: throw .refused
            }
        default: throw .absent
        }
    }

    package func owner(connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        let resolved = try ServerTransport.connectionID(connectionID)
        var connection: Int32 = 0
        let status = unsafe call { psn in unsafe SLSGetConnectionIDForPSN?(resolved, psn, &connection) }
        return try Self.present(status, connection).flatMap(ServerTransport.queryConnectionIdentity(of:))
    }

    package func pendingEventAge(connectionID: Int32? = nil) throws(WindowServerError) -> Duration? {
        let resolved = try ServerTransport.connectionID(connectionID)
        var (seconds, flags): (Double, sls_application_responsiveness) = (0, [])
        try WindowServerError.check(unsafe call { psn in unsafe SLSEventAppUnresponsiveStatus?(resolved, psn, &seconds, &flags) })
        let isUnresponsive = flags.contains(.unresponsive)
        try WindowServerError.require(!isUnresponsive || (0..<Double(Int64.max)).contains(seconds), .refused)
        return isUnresponsive ? .seconds(seconds) : nil
    }

    private static func read(_ query: (inout ProcessSerialNumber) -> CGError?) throws(WindowServerError) -> Self? {
        var psn = ProcessSerialNumber()
        return try present(query(&psn) ?? .notImplemented, Self(psn))
    }

    private static func present<Value>(_ status: CGError, _ value: Value) throws(WindowServerError) -> Value? {
        switch status {
        case .success: value
        case .invalidContext: nil
        case let failed: throw WindowServerError(failed)
        }
    }

    // --- [MUTATIONS]

    package func addToPermittedFront() throws(WindowServerError) { try WindowServerError.check(unsafe call { psn in unsafe SLPSAddToPermittedFrontPSNList?(psn) }) }
    package func removeFromPermittedFront() throws(WindowServerError) { try WindowServerError.check(unsafe call { psn in unsafe SLPSRemoveFromPermittedFrontPSNList?(psn) }) }

    package func setFront(windowID: CGWindowID = kCGNullWindowID, options: FrontOptions = [.allWindows, .causedByUser]) throws(WindowServerError) {
        try WindowServerError.check(unsafe call { psn in unsafe _SLPSSetFrontProcessWithOptions?(psn, windowID, options.rawValue) })
    }

    // --- [EVENTS]

    package func focusKeyWindow(_ windowID: CGWindowID, options: FrontOptions = .causedByUser, clicking: Bool = true) throws(WindowServerError) {
        try setFront(windowID: windowID, options: options)
        do throws(WindowServerError) { try clicking ? click(windowID) : nil } catch { throw error.afterSubmission }
    }

    package func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) {
        try WindowServerError.check(postEventRecord(Self.windowActivation(windowID: windowID, receiver: receiver, active: active)))
    }

    package func postEventRecord(_ event: CGEvent) -> CGError {
        withExtendedLifetime(event) {
            switch unsafe SLEventRecordPointer {
            case nil: .notImplemented
            case let record?: unsafe record(event).map { pointer in unsafe post(pointer) } ?? .illegalArgument
            }
        }
    }

    func postKeyFocus(_ windowID: CGWindowID, gained isGained: Bool) throws(WindowServerError) {
        let subtype = isGained ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        try post(.appKitDefined, to: windowID) { record in record[0x8A] = UInt8(subtype.rawValue) }
    }

    static func windowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) -> CGEvent {
        switch (CGEventField.windowNumber, CGEventField.compoundSubtype, CGEventType.appKitDefined, CGEvent(source: nil)) {
        case (let window?, let subtype?, let type?, let event?):
            let kind = active ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
            let values: [(field: CGEventField, value: Int64)] = [(subtype, Int64(kind.rawValue)), (.eventSourceUnixProcessID, Int64(receiver)), (window, Int64(windowID))]
            event.type = type
            values.forEach { entry in event.setIntegerValueField(entry.field, value: entry.value) }
            return event
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw .absent
        }
    }

    private func click(_ windowID: CGWindowID) throws(WindowServerError) {
        let write: (inout InlineArray<256, UInt8>) -> Void = { record in
            record.store(CGPoint(x: 300_000, y: 300_000), at: 0x20)
            record[0x3A] = 0x10
        }
        try WindowServerError.withCleanup { () throws(WindowServerError) in
            try post(.leftMouseDown, to: windowID, write)
        } cleanup: { () throws(WindowServerError) in
            try post(.leftMouseUp, to: windowID, write)
        }
    }

    private func post(_ record: UnsafeRawPointer) -> CGError { unsafe call { psn in unsafe SLPSPostEventRecordTo?(psn, record) } }

    private func post(_ kind: NSEvent.EventType, to windowID: CGWindowID, _ write: (inout InlineArray<256, UInt8>) -> Void) throws(WindowServerError) {
        var record = InlineArray<256, UInt8>(repeating: 0)
        record[0x04] = 0xF8
        record[0x08] = UInt8(kind.rawValue)
        record.store(windowID, at: 0x3C)
        write(&record)
        try WindowServerError.check(withUnsafeBytes(of: record) { buffer in unsafe buffer.baseAddress.map { pointer in unsafe post(pointer) } ?? .illegalArgument })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InlineArray where Element == UInt8 {
    mutating func store<Value: BitwiseCopyable>(_ value: Value, at offset: Int) {
        withUnsafeMutableBytes(of: &self) { buffer in unsafe buffer.storeBytes(of: value, toByteOffset: offset, as: Value.self) }
    }
}

extension CGEventField {
    package static let windowNumber = Self(rawValue: 51)
    fileprivate static let compoundSubtype = Self(rawValue: 83)
}

extension CGEventType { fileprivate static let appKitDefined = Self(rawValue: UInt32(NSEvent.EventType.appKitDefined.rawValue)) }
