internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Desktop
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) public struct ProcessSerial: Hashable, Sendable {
    @MemberwiseInit(.public) public struct FrontOptions: OptionSet, Hashable, Sendable {
        public static let allWindows = Self(rawValue: 1 << 8)
        public static let causedByUser = Self(rawValue: 1 << 9)
        public static let noWindows = Self(rawValue: 1 << 10)
        public static let dontUnhide = Self(rawValue: 1 << 11)

        public let rawValue: UInt32
    }

    package let number: UInt64

    private init(_ psn: ProcessSerialNumber) { number = UInt64(psn.highLongOfPSN) << UInt32.bitWidth | UInt64(psn.lowLongOfPSN) }

    private var psn: ProcessSerialNumber { ProcessSerialNumber(highLongOfPSN: UInt32(number >> UInt32.bitWidth), lowLongOfPSN: UInt32(truncatingIfNeeded: number)) }

    // --- [QUERIES]

    package static func of(_ process: pid_t) -> Self? {
        var psn = ProcessSerialNumber()
        return psn.findProcess(byPID: process) ? Self(psn) : nil
    }

    package static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        let parts: (UInt32?, UInt32?) = (ServerTransport.integer(userInfo?[kNSApplicationProcessSerialNumberHigh]), ServerTransport.integer(userInfo?[kNSApplicationProcessSerialNumberLow]))
        return parts.0.flatMap { high in parts.1.map { low in Self(ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low)) } }
    }

    package static func front() throws(WindowServerError) -> Self? { try read { psn in psn.getFrontProcess() } }

    package static func keyFocus() throws(WindowServerError) -> Self? {
        try read { psn in
            var flag: UInt8 = 0
            return unsafe psn.getKeyFocusProcess(flag: &flag)
        }
    }

    package static func frontProcess() throws(WindowServerError) -> pid_t? { try front()?.owner()?.process }
    package static func keyFocusProcess() throws(WindowServerError) -> pid_t? { try keyFocus()?.owner()?.process }

    package static func permittedFront() throws(WindowServerError) -> [Self] {
        let key = try WindowServerError.require(kLSPermittedFrontASNsArrayKey(), or: .absent)
        switch LSCopyMetaApplicationInformationItem(kLSDefaultSessionID, key) {
        case nil: return []
        case let listed as [AnyObject]:
            return try listed.map { entry throws(WindowServerError) in
                var psn = ProcessSerialNumber()
                try WindowServerError.require(psn.extractHighAndLowParts(of: entry), .refused)
                return Self(psn)
            }
        case _?: throw .refused
        }
    }

    package func owner(connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        let resolved = try ServerTransport.connectionID(connectionID)
        var connection = SLSConnectionID(0)
        let status = unsafe SLSConnectionID(resolved).getConnectionID(for: psn, &connection)
        return try Self.present(status, connection.rawValue).flatMap(ServerTransport.queryConnectionIdentity(of:))
    }

    package func pendingEventAge(connectionID: Int32? = nil) throws(WindowServerError) -> Duration? {
        let resolved = try ServerTransport.connectionID(connectionID)
        var (seconds, flags): (Double, sls_application_responsiveness) = (0, [])
        try WindowServerError.check(unsafe SLSConnectionID(resolved).eventAppUnresponsiveStatus(of: psn, seconds: &seconds, flags: &flags))
        let isUnresponsive = flags.contains(.unresponsive)
        try WindowServerError.require(!isUnresponsive || (0..<Double(Int64.max)).contains(seconds), .refused)
        return isUnresponsive ? .seconds(seconds) : nil
    }

    private static func read(_ query: (inout ProcessSerialNumber) -> CGError) throws(WindowServerError) -> Self? {
        var psn = ProcessSerialNumber()
        return try present(query(&psn), Self(psn))
    }

    private static func present<Value>(_ status: CGError, _ value: Value) throws(WindowServerError) -> Value? {
        switch status {
        case .success: value
        case .invalidContext: nil
        case let failed: throw WindowServerError(failed)
        }
    }

    // --- [MUTATIONS]

    package func setPermittedFront(_ permitted: Bool) throws(WindowServerError) { try WindowServerError.check(psn.setPermittedFront(permitted)) }

    package func setFront(windowID: CGWindowID = kCGNullWindowID, options: FrontOptions = [.allWindows, .causedByUser]) throws(WindowServerError) {
        try WindowServerError.check(psn.setFrontProcess(window: windowID, options: options.rawValue))
    }

    // --- [EVENTS]

    package func focusKeyWindow(_ windowID: CGWindowID, options: FrontOptions) throws(WindowServerError) {
        try setFront(windowID: windowID, options: options)
        do throws(WindowServerError) { try click(windowID) } catch { throw error.afterSubmission }
    }

    package func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) {
        let event = try Self.windowActivation(windowID: windowID, receiver: receiver, active: active)
        try WindowServerError.check(psn.postEventRecord(of: event))
    }

    func postKeyFocus(_ windowID: CGWindowID, gained isGained: Bool) throws(WindowServerError) {
        let subtype = isGained ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        try post(.appKitDefined, to: windowID) { record in unsafe record.data.compound.subType = subtype.rawValue }
    }

    static func windowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) -> CGEvent {
        let event = try WindowServerError.require(CGEvent(source: nil), or: .absent)
        let kind = active ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        event.type = .appKitDefined
        event.setIntegerValueField(.eventSubtype, value: Int64(kind.rawValue))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
        event.setIntegerValueField(.windowNumber, value: Int64(windowID))
        return event
    }

    func click(_ windowID: CGWindowID) throws(WindowServerError) {
        let bounds = try WindowServerError.catching { try Display.ids().reduce(CGRect.null) { $0.union($1.bounds) } }
        try WindowServerError.require(bounds.isFiniteNonEmpty, .absent)
        let write: (inout SLSEventRecord) -> Void = { record in
            record.window_location = CGPoint(x: bounds.width.nextUp, y: bounds.height.nextUp)
            record.flags = UInt32(CGEventFlags.maskCommand.rawValue)
        }
        try WindowServerError.withCleanup { () throws(WindowServerError) in
            try post(.leftMouseDown, to: windowID, write)
        } cleanup: { () throws(WindowServerError) in
            try post(.leftMouseUp, to: windowID, write)
        }
    }

    private func post(_ kind: NSEvent.EventType, to windowID: CGWindowID, _ write: (inout SLSEventRecord) -> Void) throws(WindowServerError) {
        var record = SLSEventRecord(type: UInt32(kind.rawValue), window: windowID)
        write(&record)
        try WindowServerError.check(psn.postEventRecord(record))
    }
}
