internal import Algorithms
public import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import Privacy
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class EventTap: Sendable {
    public enum Source: Hashable, Sendable {
        case location(CGEventTapLocation)
        case process(pid_t)
    }

    @safe private final class Callback: Sendable {
        let receive: @Sendable (CGEventTapProxy, CGEventType, CGEvent) -> CGEvent?

        init(_ tap: EventTap, listenOnly: Bool, handler: @escaping @Sendable (EventTap, CGEventTapProxy, CGEventType, CGEvent) -> CGEvent?) {
            unsafe receive = { [weak tap] proxy, type, event in
                switch tap {
                case let tap? where !tap.invalidated.load(ordering: .acquiring):
                    let result = unsafe handler(tap, proxy, type, event)
                    return listenOnly ? event : result
                case .some, nil: return event
                }
            }
        }
    }

    private struct Installation: Sendable {
        let port: CFMachPort
        let callback: Callback
        let thread: DedicatedRunLoopThread

        var isEnabled: Bool {
            get { CGEvent.tapIsEnabled(tap: port) }
            nonmutating set { CGEvent.tapEnable(tap: port, enable: newValue) }
        }

        func invalidate() {
            isEnabled = false
            thread.perform {
                CFMachPortInvalidate(port)
                extendLifetime(callback)
            }
        }
    }

    private static let eventThread = DedicatedRunLoopThread(name: String(reflecting: EventTap.self), qualityOfService: .userInteractive)
    private let invalidated = Atomic(false)
    private let live = Mutex<Installation?>(nil)

    public init(
        _ origin: Source, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap, enabled: Bool = true,
        thread: DedicatedRunLoopThread? = nil, handler: @escaping @Sendable (EventTap, CGEventTapProxy, CGEventType, CGEvent) -> CGEvent?
    ) throws(WindowServerError) {
        let thread = thread ?? Self.eventThread
        let listenOnly = options == .listenOnly
        try thread.run { [self] () throws(WindowServerError) in
            let callback = unsafe Callback(self, listenOnly: listenOnly, handler: handler)
            defer { extendLifetime(callback) }
            let context = unsafe Unmanaged.passUnretained(callback).toOpaque()
            let created: CFMachPort? =
                switch origin {
                case .location(let location): unsafe CGEvent.tapCreate(tap: location, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: Self.receive, userInfo: context)
                case .process(let pid): unsafe CGEvent.tapCreateForPid(pid: pid, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: Self.receive, userInfo: context)
                }
            let port = try WindowServerError.require(created, or: (listenOnly ? Permission.listenEvent : .accessibility).missing.map(WindowServerError.privacy) ?? .refused)
            CGEvent.tapEnable(tap: port, enable: enabled)
            switch CFMachPortCreateRunLoopSource(nil, port, 0) {
            case nil:
                CFMachPortInvalidate(port)
                throw .refused
            case let source?:
                live.withLock { $0 = Installation(port: port, callback: callback, thread: thread) }
                CFRunLoopAddSource(thread.runLoop, source, .commonModes)
            }
        }
    }

    private static let receive: CGEventTapCallBack = { proxy, type, event, context in
        let callback = unsafe context.map { address in unsafe Unmanaged<Callback>.fromOpaque(address).takeUnretainedValue() }
        defer { extendLifetime(callback) }
        switch callback.map({ unsafe $0.receive(proxy, type, event) }) {
        case .some(nil): return nil
        case .some(let replacement?) where replacement !== event: return unsafe Unmanaged.passRetained(replacement)
        default: return unsafe Unmanaged.passUnretained(event)
        }
    }

    deinit { invalidate() }

    public var isEnabled: Bool {
        get { live.withLock { $0?.isEnabled == true } }
        set { live.withLock { $0?.isEnabled = newValue } }
    }

    public static func installed() throws(WindowServerError) -> [CGEventTapInformation] {
        var count: UInt32 = 0
        try WindowServerError.check(unsafe CGGetEventTapList(0, nil, &count))
        let capacity = count == .max ? count : count + 1
        return try unsafe [CGEventTapInformation](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(WindowServerError) in
            try WindowServerError.check(unsafe CGGetEventTapList(capacity, buffer.baseAddress, &count))
            written = min(Int(count), buffer.count)
            try WindowServerError.require(count < capacity, .init(CGError.rangeCheck))
        }
    }

    public static func overlapping(
        processID: pid_t, locations: Set<CGEventTapLocation> = [.cghidEventTap, .cgSessionEventTap], options: Set<CGEventTapOptions> = [.defaultTap], includeProcessSpecific: Bool = false,
        reading read: () throws(WindowServerError) -> [CGEventTapInformation] = { () throws(WindowServerError) in try EventTap.installed() }
    ) throws(WindowServerError) -> [pid_t: [CGEventTapInformation]]? {
        let (external, own) = try read().lazy.filter { tap in
            tap.enabled && options.contains(tap.options) && (includeProcessSpecific || tap.processBeingTapped == 0) && locations.contains(tap.tapPoint)
        }.partitioned { $0.tappingProcess == processID }
        let mask = own.lazy.map(\.eventsOfInterest).reduce(CGEventMask.zero, |)
        return mask == 0 ? nil : Dictionary(grouping: external.lazy.filter { $0.eventsOfInterest & mask != 0 }, by: \.tappingProcess)
    }

    public func invalidate() {
        invalidated.store(true, ordering: .releasing)
        live.withLock { $0.take() }?.invalidate()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public static func symbolicHotKeys(in ids: some Sequence<UInt32> = UInt32.zero..<512) throws(WindowServerError) -> [UInt32: (character: UInt16, keyCode: CGKeyCode, flags: CGEventFlags)] {
        let assignments = try ids.uniqued().map { id throws(WindowServerError) -> (UInt32, (character: UInt16, keyCode: CGKeyCode, flags: CGEventFlags))? in
            var (character, keyCode, modifiers): (UInt16, CGKeyCode, UInt64) = (0, .max, 0)
            let status = unsafe CGSSymbolicHotKey(id).getValue(keyEquivalent: &character, keyCode: &keyCode, modifiers: &modifiers)
            try WindowServerError.require(status != .notImplemented, .init(status))
            return status == .success && keyCode != .max ? (id, (character, keyCode, CGEventFlags(rawValue: modifiers))) : nil
        }
        return Dictionary(uniqueKeysWithValues: assignments.compacted())
    }

    public static func isSymbolicHotKeyEnabled(_ id: UInt32) -> Bool? {
        var isEnabled = false
        return unsafe CGSSymbolicHotKey(id).getEnabled(&isEnabled) == .success ? isEnabled : nil
    }

    public static func setSymbolicHotKey(_ id: UInt32, enabled: Bool) throws(WindowServerError) { try WindowServerError.check(CGSSymbolicHotKey(id).setEnabled(enabled)) }
}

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
        let number = Int64(window.id)
        switch point {
        case let point?:
            try WindowServerError.check(event.setWindowLocation(CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY)))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
        case nil: try WindowServerError.require(version != nil, .absent)
        }
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.ownerPID))
        event.setIntegerValueField(.windowNumber, value: number)
        try WindowServerError.require(version.map { transport.authenticateEvent(event, window.ownerPID, $0) } != false, .refused)
        post(event, to: window.ownerPID)
    }
}

extension CGEvent {
    fileprivate var pointerLocation: CGPoint? {
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
            .tabletPointer:
            location
        default: nil
        }
    }
}
