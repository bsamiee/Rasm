internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func post(_ event: CGEvent, to window: WindowRecord) throws(WindowServerError) {
        let target = try currentWindow(matching: window, or: .notOpen)
        let point = event.pointerLocation
        try WindowServerError.require(point == nil || target.bounds == window.bounds, .notOpen)
        try WindowServerError.require(point.map(target.bounds.contains) != false, .init(CGError.illegalArgument))
        let process = try transport.processInstance(target.ownerPID)
        try WindowServerError.require(process.pid == target.ownerPID, .notOpen)
        let version = try eventVersion(for: target, typing: point == nil)
        try WindowServerError.require(transport.processInstance(target.ownerPID) == process, .noSuchProcess)
        try post(event, to: target, at: point, version: version)
    }

    package func eventVersion(for window: WindowRecord, typing: Bool) throws(WindowServerError) -> UInt32? {
        let pid = window.ownerPID
        let connection =
            switch (window.ownerConnection, transport.windowOwner) {
            case (0, let owner?): try withQueryConnection { owner(window.id, $0) }
            case (let id, _): id
            }
        let direct = try connection == 0 ? nil : transport.connectionIdentity(connection)
        let owner = try WindowServerError.catching { () -> (process: pid_t, version: UInt32)? in
            switch try direct ?? ProcessSerial.of(pid)?.owner(connectionID: sharedConnectionID) {
            case let match?: return match
            case nil:
                let rows = try windows(reading: [])
                let connections = rows.lazy.filter { $0.ownerPID == pid }.map(\.ownerConnection)
                let candidates = connections.filter { $0 != 0 && $0 != connection }.uniqued()
                return try candidates.firstNonNil(transport.connectionIdentity)
            }
        }
        return switch owner {
        case (pid, let version)?: version
        case _?: throw .notOpen
        case nil where typing: throw .absent
        case nil: nil
        }
    }

    package func post(_ event: CGEvent, to window: WindowRecord, version: UInt32?) throws(WindowServerError) { try post(event, to: window, at: event.pointerLocation, version: version) }

    private func post(_ event: CGEvent, to window: WindowRecord, at point: CGPoint?, version: UInt32?) throws(WindowServerError) {
        let field = try WindowServerError.require(CGEventField.windowNumber, or: .absent)
        switch point {
        case let point?:
            let locate = try WindowServerError.require(SLEventSetWindowLocation, or: .absent)
            locate(event, CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY))
        case nil: try WindowServerError.require(version != nil, .absent)
        }
        let number = Int64(window.id)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.ownerPID))
        event.setIntegerValueField(field, value: number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
        try WindowServerError.require(version.map { transport.authenticateEvent(event, window.ownerPID, $0) } != false, .refused)
        post(event, to: window.ownerPID)
    }
}

extension CGEvent {
    fileprivate var pointerLocation: CGPoint? {
        switch type {
        case .keyDown, .keyUp, .flagsChanged: nil
        default: location
        }
    }
}
