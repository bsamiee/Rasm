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

    package func focusKeyWindow(_ windowID: CGWindowID, options: FrontOptions, clicking: Bool = true) throws(WindowServerError) {
        try setFront(windowID: windowID, options: options)
        do throws(WindowServerError) { try clicking ? click(windowID) : nil } catch { throw error.afterSubmission }
    }

    package func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) {
        let event = try Self.windowActivation(windowID: windowID, receiver: receiver, active: active)
        let record = try unsafe WindowServerError.require(SLEventRecordPointer, or: .init(CGError.notImplemented))
        try withExtendedLifetime(event) { event throws(WindowServerError) in
            let pointer = try unsafe WindowServerError.require(record(event), or: .init(CGError.illegalArgument))
            try WindowServerError.check(unsafe post(pointer))
        }
    }

    func postKeyFocus(_ windowID: CGWindowID, gained isGained: Bool) throws(WindowServerError) {
        let subtype = isGained ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        try post(.appKitDefined, to: windowID) { record in record[0x8A] = UInt8(subtype.rawValue) }
    }

    static func windowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) -> CGEvent {
        let event = try WindowServerError.require(CGEvent(source: nil), or: .absent)
        let kind = active ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        event.type = try WindowServerError.require(CGEventType.appKitDefined, or: .absent)
        event.setIntegerValueField(try WindowServerError.require(CGEventField.compoundSubtype, or: .absent), value: Int64(kind.rawValue))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
        event.setIntegerValueField(try WindowServerError.require(CGEventField.windowNumber, or: .absent), value: Int64(windowID))
        return event
    }

    private func click(_ windowID: CGWindowID) throws(WindowServerError) {
        let write: (inout MutableRawSpan) -> Void = { record in
            record.storeBytes(of: .init(repeating: 300_000), toByteOffset: 0x20, as: SIMD2<Double>.self)
            record[0x3A] = 0x10
        }
        try WindowServerError.withCleanup { () throws(WindowServerError) in
            try post(.leftMouseDown, to: windowID, write)
        } cleanup: { () throws(WindowServerError) in
            try post(.leftMouseUp, to: windowID, write)
        }
    }

    private func post(_ record: UnsafeRawPointer) -> CGError { unsafe call { psn in unsafe SLPSPostEventRecordTo?(psn, record) } }

    private func post(_ kind: NSEvent.EventType, to windowID: CGWindowID, _ write: (inout MutableRawSpan) -> Void) throws(WindowServerError) {
        var record = InlineArray<256, UInt8>(repeating: 0)
        var bytes = MutableRawSpan(bytesOf: &record)
        bytes[0x04] = 0xF8
        bytes[0x08] = UInt8(kind.rawValue)
        bytes.storeBytes(of: windowID, toByteOffset: 0x3C, as: CGWindowID.self)
        write(&bytes)
        try WindowServerError.check(withUnsafePointer(to: record) { pointer in unsafe post(pointer) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventField {
    static let windowNumber = Self(rawValue: 51)
    fileprivate static let compoundSubtype = Self(rawValue: 83)
}

extension CGEventType { fileprivate static let appKitDefined = Self(rawValue: UInt32(NSEvent.EventType.appKitDefined.rawValue)) }
