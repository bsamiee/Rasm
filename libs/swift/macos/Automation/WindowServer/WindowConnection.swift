import Concurrency
@unsafe @preconcurrency import CoreFoundation
import Darwin
import Encoding
import Foundation
import Logging
import Processes
import SPI.SkyLight
import Synchronization
import System

// --- [TYPES] ---------------------------------------------------------------------------

enum WindowNotification: String, CaseIterable, Encodable, Sendable {
    case created
    case destroyed
    case moved
    case resized
    case reordered
    case levelChanged
    case shown
    case hidden
    case addedToSpace
    case removedFromSpace
    case activeSpaceChanged
    case appUnresponsive
    case appResponsive
    case secureInputEnabled
    case secureInputDisabled

    fileprivate static let byWire: [SLSWindowNotification: Self] = Dictionary(
        uniqueKeysWithValues: allCases.compactMap { notification in notification.wire.map { wire in (wire.type, notification) } }
    )
    fileprivate static let windowed: Set<Self> = Set(allCases.filter { notification in notification.wire?.window != nil })

    fileprivate var wire: (type: SLSWindowNotification, size: Int, window: Int?, owner: Int?, space: Int?)? {
        let windowSize: Int = MemoryLayout<CGWindowID>.size
        let spaced: (size: Int, window: Int?, space: Int?) = (
            MemoryLayout<SLSSpaceNotificationPayload>.size, MemoryLayout<SLSSpaceNotificationPayload>.offset(of: \.window), MemoryLayout<SLSSpaceNotificationPayload>.offset(of: \.space),
        )
        let addressed: (size: Int, owner: Int?) = (MemoryLayout<SLSProcessNotificationPayload>.size, MemoryLayout<SLSProcessNotificationPayload>.offset(of: \.process))
        return switch self {
            case .created: (.windowCreated, windowSize, 0, nil, nil)
            case .destroyed: (.windowDestroyed, windowSize, 0, nil, nil)
            case .moved: (.windowMoved, windowSize, 0, nil, nil)
            case .resized: (.windowResized, windowSize, 0, nil, nil)
            case .reordered: (.windowReordered, windowSize, 0, nil, nil)
            case .shown: (.windowShown, windowSize, 0, nil, nil)
            case .hidden: (.windowHidden, windowSize, 0, nil, nil)
            case .addedToSpace: (.windowAddedToSpace, spaced.size, spaced.window, nil, spaced.space)
            case .removedFromSpace: (.windowRemovedFromSpace, spaced.size, spaced.window, nil, spaced.space)
            case .activeSpaceChanged: (.activeSpaceChanged, 0, nil, nil, nil)
            case .appUnresponsive: (.applicationUnresponsive, addressed.size, nil, addressed.owner, nil)
            case .appResponsive: (.applicationResponsive, addressed.size, nil, addressed.owner, nil)
            case .secureInputEnabled: (.secureInputEnabled, 0, nil, nil, nil)
            case .secureInputDisabled: (.secureInputDisabled, 0, nil, nil, nil)
            case .levelChanged: nil
        }
    }

    fileprivate func fields(of payload: RawSpan) -> Result<(window: CGWindowID?, owner: pid_t?, space: UInt64?), ApplicationFailure> {
        guard let wire, payload.byteCount >= wire.size else { return .failure(ApplicationFailure(subject: "\(self) notice", reason: .system(.badMessage))) }
        let window: CGWindowID? = wire.window.flatMap { offset in payload.loadUnaligned(fromByteOffset: offset, as: CGWindowID.self) }
        let owner: pid_t? = wire.owner.flatMap { offset in payload.loadUnaligned(fromByteOffset: offset, as: pid_t.self) }
        let space: UInt64? = wire.space.flatMap { offset in payload.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
        if (wire.window != nil && window == nil) || (wire.owner != nil && owner == nil) || (wire.space != nil && space == nil) {
            return .failure(ApplicationFailure(subject: "\(self) notice", reason: .system(.badMessage)))
        }
        return .success((window, owner, space))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

extension ProcessSerialNumber {
    init?(process: pid_t) {
        self.init()
        guard unsafe SLPSFindProcessByPID(process, &self) else { return nil }
    }

    var number: UInt64 { UInt64(highLongOfPSN) << 32 | UInt64(lowLongOfPSN) }

    func owner() throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? {
        var (serial, connection): (ProcessSerialNumber, SLSConnectionID) = (self, 0)
        let answer: CGError = unsafe SLSGetConnectionIDForPSN(SLSMainConnectionID(), &serial, &connection)
        return try present(answer, connection, subject: "connection of serial \(number)").flatMap { (connection: SLSConnectionID) throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? in
            try WindowServerConnection.owner(of: connection)
        }
    }

    func pendingEventAge() throws(ApplicationFailure) -> Duration? {
        var (serial, seconds, flags): (ProcessSerialNumber, Double, SLSApplicationResponsiveness) = (self, 0, [])
        let answer: CGError = unsafe SLSEventAppUnresponsiveStatus(SLSMainConnectionID(), &serial, &seconds, &flags)
        guard answer == .success else { throw ApplicationFailure(answer, subject: "unresponsive status of serial \(serial.number)") }
        return flags.contains(.unresponsive) ? .seconds(seconds) : nil
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class WindowServerConnection: Sendable {
    // --- [CONNECTION]

    struct Notice: Sendable {
        let notification: WindowNotification
        let window: CGWindowID?
        let owner: pid_t?
        let space: UInt64?
    }

    private struct Subscriber {
        let notifications: Set<WindowNotification>
        let owner: pid_t?
        let continuation: AsyncStream<Result<Notice, ApplicationFailure>>.Continuation
    }

    private struct Held {
        var owners: [CGWindowID: pid_t] = [:]
        var responsible: [pid_t: pid_t?] = [:]
        var requested: Result<Void, ApplicationFailure> = .success(())
        var subscribers: [UUID: Subscriber] = [:]

        mutating func recordRequest(_ answered: Result<Void, ApplicationFailure>) -> (failure: ApplicationFailure, targets: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation])? {
            guard case .success = exchange(&requested, with: answered), case .failure(let failure) = answered else { return nil }
            let targets: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation] = subscribers.values.compactMap { subscriber in
                subscriber.notifications.isDisjoint(with: WindowNotification.windowed) ? nil : subscriber.continuation
            }
            return (failure, targets)
        }
    }

    private final class State: Sendable {
        static let drain: CFMachPortCallBack = { _, _, _, info in
            let connection = SLSConnectionID(truncatingIfNeeded: Int(bitPattern: info))
            while autoreleasepool(invoking: { SLEventCreateNextEvent(connection) != nil }) {}
        }

        static let notify: SLSConnectionNotifyProc = { code, data, length, context, _ in
            guard let notification = SLSWindowNotification(rawValue: code).flatMap({ type in WindowNotification.byWire[type] }), let context = unsafe context else { return }
            let state: State = unsafe Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
            let count: Int = unsafe data == nil || length < 0 ? 0 : length
            let payload: RawSpan = unsafe UnsafeRawBufferPointer(start: data, count: count).bytes
            let fields: Result<(window: CGWindowID?, owner: pid_t?, space: UInt64?), ApplicationFailure> = notification.fields(of: payload)
            let read: (window: CGWindowID?, owner: pid_t?, space: UInt64?)? = if case .success(let read) = fields { read } else { nil }
            let owner: pid_t? = read?.owner ?? read?.window.flatMap { window in state.owner(of: window, after: notification) }
            let notice: Result<Notice, ApplicationFailure> = fields.map { fields in Notice(notification: notification, window: fields.window, owner: owner, space: fields.space) }
            let broadcast: Bool = read.map { read in read.window == nil && read.owner == nil } ?? true
            let subscribers: [Subscriber] = state.held.withLock { held in held.subscribers.values.filter { subscriber in subscriber.notifications.contains(notification) } }
            let direct: Bool = broadcast || subscribers.allSatisfy { subscriber in [nil, owner].contains(subscriber.owner) }
            let responsible: Result<pid_t?, ApplicationFailure> =
                if direct {
                    .success(owner)
                } else if let owner {
                    state.cachedResponsible(of: owner)
                } else {
                    .success(nil)
                }
            for subscriber in subscribers {
                let delivered: Result<Notice, ApplicationFailure>? =
                    switch (broadcast || [nil, owner].contains(subscriber.owner), responsible) {
                        case (true, _): notice
                        case (false, .success(let responsible)) where responsible == subscriber.owner: notice
                        case (false, .failure(let failure)): .failure(failure)
                        case (false, .success): nil
                    }
                if let delivered { subscriber.continuation.yield(delivered) }
            }
        }

        let connection: SLSConnectionID
        let runLoopSource: Mutex<RunLoopSource?>
        let registered: Mutex<(wires: [SLSWindowNotification], closed: Bool)>
        let held: Mutex<Held> = Mutex(Held())

        init() throws(ApplicationFailure) {
            let subject: String = "window server notices"
            guard SLSMainConnectionID() != 0 else { throw ApplicationFailure(.invalidConnection, subject: subject) }
            var (connection, port): (SLSConnectionID, mach_port_t) = (0, mach_port_t(MACH_PORT_NULL))
            let opened: CGError = unsafe SLSNewConnection(0, &connection)
            guard opened == .success else { throw ApplicationFailure(opened, subject: subject) }
            let listened: CGError = unsafe SLSGetEventPort(connection, &port)
            var context = unsafe CFMachPortContext(version: 0, info: UnsafeMutableRawPointer(bitPattern: Int(connection)), retain: nil, release: nil, copyDescription: nil)
            let created: CFMachPort? = unsafe listened == .success ? CFMachPortCreateWithPort(nil, port, Self.drain, &context, nil) : nil
            guard let created else {
                if port != mach_port_t(MACH_PORT_NULL) {
                    _ = unsafe mach_port_deallocate(mach_task_self_, port)
                }
                let failure = listened == .success ? ApplicationFailure(subject: subject, reason: .refused) : ApplicationFailure(listened, subject: subject)
                throw Self.release(connection).map { unreleased in ApplicationFailure(subject: subject, reason: .attempts([failure, unreleased])) } ?? failure
            }
            self.connection = connection
            runLoopSource = Mutex(nil)
            registered = Mutex(([], false))
            var installed: [SLSWindowNotification] = []
            for wire in WindowNotification.byWire.keys {
                let answer: CGError = unsafe SLSRegisterConnectionNotifyProc(connection, Self.notify, wire.rawValue, Unmanaged.passUnretained(self).toOpaque())
                if answer != .success {
                    registered.withLock { state in state.wires = installed }
                    CFMachPortInvalidate(created)
                    let failure = ApplicationFailure(answer, subject: subject)
                    throw close().map { unreleased in ApplicationFailure(subject: subject, reason: .attempts([failure, unreleased])) } ?? failure
                }
                installed.append(wire)
            }
            registered.withLock { state in state.wires = installed }
            guard let attached = RunLoopSource(port: created) else {
                CFMachPortInvalidate(created)
                let failure = ApplicationFailure(subject: subject, reason: .refused)
                throw close().map { unreleased in ApplicationFailure(subject: subject, reason: .attempts([failure, unreleased])) } ?? failure
            }
            var pending: RunLoopSource? = attached
            runLoopSource.withLock { held in held = pending.take() }
        }

        private static func release(_ connection: SLSConnectionID) -> ApplicationFailure? {
            let answer: CGError = SLSReleaseConnection(connection)
            return answer == .success ? nil : ApplicationFailure(answer, subject: "window server connection \(connection)")
        }

        func close() -> ApplicationFailure? {
            let wires: [SLSWindowNotification]? = registered.withLock { state in
                guard !state.closed else { return nil }
                state.closed = true
                return exchange(&state.wires, with: [])
            }
            guard let wires else { return nil }
            for wire in wires {
                _ = unsafe SLSRemoveConnectionNotifyProc(connection, Self.notify, wire.rawValue, Unmanaged.passUnretained(self).toOpaque())
            }
            _ = runLoopSource.withLock { source in source.take() }
            return Self.release(connection)
        }

        func requestWindowNotifications(for windows: [CGWindowID]) -> Result<Void, ApplicationFailure> {
            guard !windows.isEmpty else { return .success(()) }
            let answer: CGError = unsafe SLSRequestNotificationsForWindows(connection, windows, Int32(windows.count))
            return answer == .success ? .success(()) : .failure(ApplicationFailure(answer, subject: "window notifications"))
        }

        func owner(of window: CGWindowID, after notification: WindowNotification) -> pid_t? {
            let unknown: Bool = notification == .created && held.withLock { held in held.owners[window] == nil }
            if unknown {
                let created: Result<[(CGWindowID, pid_t)], ApplicationFailure> = Result { () throws(ApplicationFailure) in
                    try InstanceState.Window.listed(.optionIncludingWindow, relativeTo: window).map { row in (row.number, row.owner) }
                }
                let windows: Result<[CGWindowID], ApplicationFailure> = held.withLock { held in
                    switch created {
                        case .success(let rows):
                            held.owners.merge(rows) { _, listed in listed }
                            return .success(Array(held.owners.keys))
                        case .failure(let failure):
                            return .failure(failure)
                    }
                }
                let answered: Result<Void, ApplicationFailure> = windows.flatMap { ids in requestWindowNotifications(for: ids) }
                let notify = held.withLock { held in held.recordRequest(answered) }
                if let notify {
                    for target in notify.targets { target.yield(.failure(notify.failure)) }
                }
            }
            return held.withLock { (held: inout Held) -> pid_t? in
                if notification == .destroyed {
                    let removed = held.owners.removeValue(forKey: window)
                    if let removed, !held.owners.values.contains(removed) { held.responsible.removeValue(forKey: removed) }
                    return removed
                }
                return held.owners[window]
            }
        }

        private func cachedResponsible(of owner: pid_t) -> Result<pid_t?, ApplicationFailure> {
            if let hit = held.withLock({ held in held.responsible[owner] }) { return .success(hit) }
            let resolved = Result { () throws(ApplicationFailure) in try responsibleProcess(of: owner) }
            if case .success(let value) = resolved {
                held.withLock { held in held.responsible[owner] = value }
            }
            return resolved
        }
    }

    private static let logger = Logger(label: String(reflecting: WindowServerConnection.self))
    private let state: State

    init() throws(ApplicationFailure) {
        state = try State()
    }

    deinit {
        let ending: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation] = state.held.withLock { held in
            exchange(&held.subscribers, with: [:]).values.map(\.continuation)
        }
        for subscriber in ending { subscriber.finish() }
        DispatchQueue.main.async { [state] in
            if let unreleased = state.close() { Self.logger.error("window server connection release failed", error: unreleased) }
        }
    }

    // --- [NOTICES]

    func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<Notice, ApplicationFailure>> {
        let (stream, continuation) = AsyncStream<Result<Notice, ApplicationFailure>>.makeStream()
        let id = UUID()
        continuation.onTermination = { [state] _ in state.held.withLock { held in held.subscribers[id] = nil } }
        let windowed: Bool = !notifications.isDisjoint(with: WindowNotification.windowed)
        let needsList: Bool =
            windowed
            && state.held.withLock { held in
                if !held.owners.isEmpty {
                    if case .failure = held.requested { return true }
                    return false
                }
                return true
            }
        let refreshed: (listed: Result<[CGWindowID: pid_t], ApplicationFailure>, answered: Result<Void, ApplicationFailure>)? =
            if needsList {
                {
                    let listed: Result<[CGWindowID: pid_t], ApplicationFailure> = Result { () throws(ApplicationFailure) in
                        Dictionary(try InstanceState.Window.listed(.optionAll).map { row in (row.number, row.owner) }) { first, _ in first }
                    }
                    let answered: Result<Void, ApplicationFailure> = listed.flatMap { owners in state.requestWindowNotifications(for: Array(owners.keys)) }
                    return (listed, answered)
                }()
            } else {
                nil
            }
        let deliveries:
            (
                broadcast: (failure: ApplicationFailure, targets: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation])?,
                initialFailure: ApplicationFailure?
            ) = state.held.withLock { held in
                let broadcast: (failure: ApplicationFailure, targets: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation])?
                if let refreshed {
                    held.responsible.removeAll()
                    if case .success(let updated) = refreshed.listed { held.owners = updated }
                    broadcast = held.recordRequest(refreshed.answered)
                } else {
                    broadcast = nil
                }
                held.subscribers[id] = Subscriber(notifications: notifications, owner: owner, continuation: continuation)
                let initialFailure: ApplicationFailure? = if windowed, case .failure(let failure) = held.requested { failure } else { nil }
                return (broadcast, initialFailure)
            }
        if let broadcast = deliveries.broadcast {
            for target in broadcast.targets { target.yield(.failure(broadcast.failure)) }
        }
        if let failure = deliveries.initialFailure { continuation.yield(.failure(failure)) }
        return stream
    }

    // --- [QUERIES]

    static func frontProcess() throws(ApplicationFailure) -> pid_t? {
        try frontSerial().get()?.owner()?.process
    }

    static func keyFocusProcess() throws(ApplicationFailure) -> pid_t? {
        try keyFocusSerial().get()?.owner()?.process
    }

    static func focusedProcesses() -> (front: Result<pid_t?, ApplicationFailure>, keyFocus: Result<pid_t?, ApplicationFailure>) {
        (Result { () throws(ApplicationFailure) in try frontProcess() }, Result { () throws(ApplicationFailure) in try keyFocusProcess() })
    }

    static func window(at point: CGPoint) throws(ApplicationFailure) -> (number: CGWindowID, connection: SLSConnectionID)? {
        guard point.x.isFinite, point.y.isFinite else {
            throw ApplicationFailure(subject: "window position", reason: .invalidValue(.text(String(describing: point))))
        }
        let mainConnection: SLSConnectionID = SLSMainConnectionID()
        guard mainConnection != 0 else { throw ApplicationFailure(.invalidConnection, subject: "window at \(point)") }
        var (screen, local, window, connection): (CGPoint, CGPoint, CGWindowID, SLSConnectionID) = (point, .zero, kCGNullWindowID, 0)
        let answer: CGError = unsafe SLSFindWindowAndOwner(mainConnection, 0, 1, 0, &screen, &local, &window, &connection)
        guard answer == .success else { throw ApplicationFailure(answer, subject: "window at \(point)") }
        return window == kCGNullWindowID ? nil : (window, connection)
    }

    static func owner(of connection: SLSConnectionID) throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        let answer: CGError = unsafe SLSConnectionGetPIDAndVersion(connection, &process, &version)
        return try present(answer, (process, version), subject: "connection \(connection)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func responsibleProcess(of process: pid_t) throws(ApplicationFailure) -> pid_t? {
    do throws(Errno) {
        return try ProcessInstance.responsible(for: process)
    } catch  where error == .noSuchProcess || error == .notPermitted {
        return nil
    } catch {
        throw ApplicationFailure(subject: "responsible process of \(process)", reason: .system(error))
    }
}

func frontSerial() -> Result<ProcessSerialNumber?, ApplicationFailure> {
    var front = ProcessSerialNumber()
    let answer: CGError = unsafe SLPSGetFrontProcess(&front)
    return Result { () throws(ApplicationFailure) in try present(answer, front, subject: "front process") }
}

func keyFocusSerial() -> Result<ProcessSerialNumber?, ApplicationFailure> {
    var (keyFocus, flag): (ProcessSerialNumber, UInt8) = (ProcessSerialNumber(), 0)
    let answer: CGError = unsafe SLPSGetKeyFocusProcess(&keyFocus, &flag)
    return Result { () throws(ApplicationFailure) in try present(answer, keyFocus, subject: "key-focus process") }
}

func focusedSerials() -> (front: Result<ProcessSerialNumber?, ApplicationFailure>, keyFocus: Result<ProcessSerialNumber?, ApplicationFailure>) {
    (frontSerial(), keyFocusSerial())
}

private func present<Value>(_ answer: CGError, _ value: Value, subject: @autoclosure () -> String) throws(ApplicationFailure) -> Value? {
    switch (answer, answer.rawValue) {
        case (.success, _): value
        case (.invalidConnection, _), (_, Int32(procNotFound)): nil
        case (_, _): throw ApplicationFailure(answer, subject: subject())
    }
}
