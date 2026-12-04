import AppKit
import CasePathsCore
@unsafe @preconcurrency import CoreFoundation
import Darwin
import Files
import Foundation
import Logging
import OrderedCollections
import Processes
import SPI.AppKit
import SPI.LaunchServices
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
        let window: CGWindowID? = if let offset = wire.window { payload.load(fromByteOffset: offset, as: CGWindowID.self) } else { nil }
        let owner: pid_t? = if let offset = wire.owner { payload.load(fromByteOffset: offset, as: pid_t.self) } else { nil }
        let space: UInt64? = if let offset = wire.space { payload.load(fromByteOffset: offset, as: UInt64.self) } else { nil }
        return .success((window, owner, space))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Equatable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    fileprivate static func read(_ iterator: SLSSpaceIterator, on displays: [UInt64: UUID] = [:]) -> [Self] {
        Array(
            sequence(state: iterator) { (iterator: inout SLSSpaceIterator) -> Self? in
                guard SLSSpaceIteratorAdvance(iterator) else { return nil }
                let id: UInt64 = SLSSpaceIteratorGetSpaceID(iterator)
                return Self(id: id, type: SLSSpaceIteratorGetType(iterator), shown: SLSSpaceIteratorGetAttributes(iterator).contains(.orderedIn), display: displays[id])
            }
        )
    }
}

extension InstanceState.Window {
    static func querySpaces(of rows: [Self]) throws(ApplicationFailure) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let subject: String = "Spaces of \(rows.count) windows"
        let connection: SLSConnectionID = SLSMainConnectionID()
        guard connection != 0 else { throw ApplicationFailure(subject: subject, reason: .windowServer(.invalidConnection)) }
        guard let result = SLSWindowQueryWindows(connection, rows.map(\.number) as CFArray, [.spaces, .managedDisplays]) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        guard let windows = SLSWindowQueryResultCopyWindows(result), let displays = SLSWindowQueryResultCopyManagedDisplays(result) else {
            throw ApplicationFailure(subject: subject, reason: .system(.noMemory))
        }
        let managed: [(display: UUID, spaces: SLSSpaceIterator?)] = Array(
            sequence(state: displays) { (displays: inout SLSManagedDisplayIterator) -> (display: UUID, spaces: SLSSpaceIterator?)? in
                guard SLSManagedDisplayIteratorAdvance(displays) else { return nil }
                let bytes: CFUUIDBytes = SLSManagedDisplayIteratorGetUUIDBytes(displays)
                let display = UUID(
                    uuid: (
                        bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3, bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7, bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
                        bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
                    )
                )
                return (display, SLSManagedDisplayIteratorCopyManagedSpaces(displays))
            }
        )
        let displayed: [[(UInt64, UUID)]] = try managed.map { display throws(ApplicationFailure) -> [(UInt64, UUID)] in
            guard let spaces = display.spaces else { throw ApplicationFailure(subject: "Spaces of display \(display.display)", reason: .system(.noMemory)) }
            return Space.read(spaces).map { space in (space.id, display.display) }
        }
        let screens: [UInt64: UUID] = Dictionary(displayed.joined()) { first, _ in first }
        let read: [(number: CGWindowID, parent: CGWindowID, tags: SLSWindowTags, spaces: SLSSpaceIterator?)] = Array(
            sequence(state: windows) { (windows: inout SLSWindowIterator) -> (number: CGWindowID, parent: CGWindowID, tags: SLSWindowTags, spaces: SLSSpaceIterator?)? in
                guard SLSWindowIteratorAdvance(windows) else { return nil }
                return (SLSWindowIteratorGetWindowID(windows), SLSWindowIteratorGetParentID(windows), SLSWindowIteratorGetTags(windows), SLSWindowIteratorCopySpaces(windows))
            }
        )
        let placements: [(CGWindowID, (parent: CGWindowID?, minimized: Bool, spaces: [Space]))] = try read.map {
            window throws(ApplicationFailure) -> (CGWindowID, (parent: CGWindowID?, minimized: Bool, spaces: [Space])) in
            guard let spaces = window.spaces else { throw ApplicationFailure(subject: "Spaces of window \(window.number)", reason: .system(.noMemory)) }
            return (window.number, (window.parent == kCGNullWindowID ? nil : window.parent, window.tags.contains(.minimized), Space.read(spaces, on: screens)))
        }
        let placed: [CGWindowID: (parent: CGWindowID?, minimized: Bool, spaces: [Space])] = Dictionary(placements) { first, _ in first }
        return rows.map { row in
            guard let placement = placed[row.number] else { return row }
            var queried: Self = row
            (queried.parent, queried.minimized, queried.spaces) = placement
            return queried
        }
    }
}

extension ProcessSerialNumber {
    init?(process: pid_t) {
        self.init()
        guard unsafe SLPSFindProcessByPID(process, &self) else { return nil }
    }

    fileprivate var number: UInt64 { UInt64(highLongOfPSN) << 32 | UInt64(lowLongOfPSN) }

    func owner() throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? {
        var (serial, connection): (ProcessSerialNumber, SLSConnectionID) = (self, 0)
        let answer: CGError = unsafe SLSGetConnectionIDForPSN(SLSMainConnectionID(), &serial, &connection)
        return try present(answer, connection, subject: "connection of serial \(number)").flatMap { (connection: SLSConnectionID) throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? in
            try WindowServerConnection.owner(of: connection)
        }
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
        var requested: Result<Void, ApplicationFailure> = .success(())
        var subscribers: [UUID: Subscriber] = [:]

        mutating func request(_ listed: Result<[CGWindowID: pid_t], ApplicationFailure>, on connection: SLSConnectionID) {
            let answered: Result<Void, ApplicationFailure> = listed.flatMap { (listed: [CGWindowID: pid_t]) -> Result<Void, ApplicationFailure> in
                let windows: [CGWindowID] = Array(listed.keys)
                let answer: CGError = unsafe SLSRequestNotificationsForWindows(connection, windows, Int32(windows.count))
                return answer == .success ? .success(()) : .failure(ApplicationFailure(subject: "window notifications", reason: .windowServer(answer)))
            }
            owners = listed[case: \.success] ?? owners
            guard case .success = exchange(&requested, with: answered), case .failure(let failure) = answered else { return }
            for subscriber in subscribers.values where !subscriber.notifications.isDisjoint(with: WindowNotification.windowed) { subscriber.continuation.yield(.failure(failure)) }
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
            let payload: RawSpan = unsafe UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : length).bytes
            let fields: Result<(window: CGWindowID?, owner: pid_t?, space: UInt64?), ApplicationFailure> = notification.fields(of: payload)
            let read: (window: CGWindowID?, owner: pid_t?, space: UInt64?)? = if case .success(let read) = fields { read } else { nil }
            let owner: pid_t? = read?.owner ?? read?.window.flatMap { window in state.owner(of: window, after: notification) }
            let notice: Result<Notice, ApplicationFailure> = fields.map { fields in Notice(notification: notification, window: fields.window, owner: owner, space: fields.space) }
            let broadcast: Bool = read.map { read in read.window == nil && read.owner == nil } ?? true
            let subscribers: [Subscriber] = state.held.withLock { held in held.subscribers.values.filter { subscriber in subscriber.notifications.contains(notification) } }
            let direct: Bool = broadcast || subscribers.allSatisfy { subscriber in [nil, owner].contains(subscriber.owner) }
            let responsible: Result<pid_t?, ApplicationFailure> =
                direct ? .success(owner) : Result { () throws(ApplicationFailure) in try owner.flatMap { (owner: pid_t) throws(ApplicationFailure) -> pid_t? in try responsibleProcess(of: owner) } }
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
        let port: CFMachPort
        let source: CFRunLoopSource
        let held: Mutex<Held> = Mutex(Held())

        init() throws(ApplicationFailure) {
            let subject: String = "window server notices"
            guard SLSMainConnectionID() != 0 else { throw ApplicationFailure(subject: subject, reason: .windowServer(.invalidConnection)) }
            var (connection, port): (SLSConnectionID, mach_port_t) = (0, mach_port_t(MACH_PORT_NULL))
            let opened: CGError = unsafe SLSNewConnection(0, &connection)
            guard opened == .success else { throw ApplicationFailure(subject: subject, reason: .windowServer(opened)) }
            let listened: CGError = unsafe SLSGetEventPort(connection, &port)
            var context = unsafe CFMachPortContext(version: 0, info: UnsafeMutableRawPointer(bitPattern: Int(connection)), retain: nil, release: nil, copyDescription: nil)
            let created: CFMachPort? = unsafe listened == .success ? CFMachPortCreateWithPort(nil, port, Self.drain, &context, nil) : nil
            let source: CFRunLoopSource? = created.flatMap { created in CFMachPortCreateRunLoopSource(nil, created, 0) }
            guard let created, let source else {
                if let created { CFMachPortInvalidate(created) }
                let failure = ApplicationFailure(subject: subject, reason: listened == .success ? .refused : .windowServer(listened))
                throw Self.release(connection).map { unreleased in ApplicationFailure(subject: subject, reason: .attempts([failure, unreleased])) } ?? failure
            }
            (self.connection, self.port, self.source) = (connection, created, source)
            let refused: CGError? = WindowNotification.byWire.keys.lazy.map { wire in
                unsafe SLSRegisterConnectionNotifyProc(connection, Self.notify, wire.rawValue, Unmanaged.passUnretained(self).toOpaque())
            }.first { answer in answer != .success }
            if let refused {
                let failure = ApplicationFailure(subject: subject, reason: .windowServer(refused))
                throw close().map { unreleased in ApplicationFailure(subject: subject, reason: .attempts([failure, unreleased])) } ?? failure
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        private static func release(_ connection: SLSConnectionID) -> ApplicationFailure? {
            let answer: CGError = SLSReleaseConnection(connection)
            return answer == .success ? nil : ApplicationFailure(subject: "window server connection \(connection)", reason: .windowServer(answer))
        }

        func close() -> ApplicationFailure? {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(port)
            return Self.release(connection)
        }

        func owner(of window: CGWindowID, after notification: WindowNotification) -> pid_t? {
            let unknown: Bool = notification == .created && held.withLock { held in held.owners[window] == nil }
            let created: Result<[(CGWindowID, pid_t)], ApplicationFailure>? =
                unknown ? Result { () throws(ApplicationFailure) in try InstanceState.Window.listed(.optionIncludingWindow, relativeTo: window).map { row in (row.number, row.owner) } } : nil
            return held.withLock { (held: inout Held) -> pid_t? in
                if let created {
                    let owners: Result<[CGWindowID: pid_t], ApplicationFailure> = created.map { rows in held.owners.merging(rows) { _, listed in listed } }
                    held.request(owners, on: connection)
                }
                return notification == .destroyed ? held.owners.removeValue(forKey: window) : held.owners[window]
            }
        }
    }

    private static let logger = Logger(label: String(reflecting: WindowServerConnection.self))
    private let state: State

    init() throws(ApplicationFailure) {
        state = try State()
    }

    deinit {
        let ending: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation] = state.held.withLock { held in held.subscribers.values.map(\.continuation) }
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
        let listed: Result<[CGWindowID: pid_t], ApplicationFailure>? =
            windowed ? Result { () throws(ApplicationFailure) in Dictionary(try InstanceState.Window.listed(.optionAll).map { row in (row.number, row.owner) }) { first, _ in first } } : nil
        state.held.withLock { held in
            if let listed { held.request(listed, on: state.connection) }
            held.subscribers[id] = Subscriber(notifications: notifications, owner: owner, continuation: continuation)
            if windowed, case .failure(let failure) = held.requested { continuation.yield(.failure(failure)) }
        }
        return stream
    }

    // --- [QUERIES]

    static func focusedProcesses() -> (front: Result<pid_t?, ApplicationFailure>, keyFocus: Result<pid_t?, ApplicationFailure>) {
        let focused = focusedSerials()
        let process = { (serial: ProcessSerialNumber?) -> Result<pid_t?, ApplicationFailure> in Result { () throws(ApplicationFailure) -> pid_t? in try serial?.owner()?.process } }
        return (focused.front.flatMap(process), focused.keyFocus.flatMap(process))
    }

    static func window(at point: CGPoint) throws(ApplicationFailure) -> (number: CGWindowID, connection: SLSConnectionID)? {
        var (screen, local, window, connection): (CGPoint, CGPoint, CGWindowID, SLSConnectionID) = (point, .zero, kCGNullWindowID, 0)
        let answer: CGError = unsafe SLSFindWindowAndOwner(SLSMainConnectionID(), 0, 1, 0, &screen, &local, &window, &connection)
        guard answer == .success else { throw ApplicationFailure(subject: "window at \(Int(point.x)),\(Int(point.y))", reason: .windowServer(answer)) }
        return window == kCGNullWindowID ? nil : (window, connection)
    }

    static func owner(of connection: SLSConnectionID) throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        let answer: CGError = unsafe SLSConnectionGetPIDAndVersion(connection, &process, &version)
        return try present(answer, (process, version), subject: "connection \(connection)")
    }
}

package final class ForegroundGrant: Sendable {
    // --- [STATE]

    private struct Held {
        let launches: any NSObjectProtocol
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedDictionary<UInt64, ProcessSerialNumber> = [:]
        var joined: Result<Void, ApplicationFailure> = .success(())

        init() {
            launches = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { notification in
                let high = notification.userInfo?[kNSApplicationProcessSerialNumberHighKey] as? UInt32
                let low = notification.userInfo?[kNSApplicationProcessSerialNumberLowKey] as? UInt32
                guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let high, let low else { return }
                let serial = ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low)
                ForegroundGrant.shared.state.withLock { (state: inout State) in
                    guard let joining = state.held, let journal = state.journal, joining.permits(application), joining.listed[serial.number] == nil else { return }
                    let added: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try ForegroundGrant.add([serial], to: journal) }
                    state.held?.listed[serial.number] = serial
                    state.held?.joined = joining.joined.flatMap { _ in added }
                }
            }
        }

        func permits(_ application: NSRunningApplication) -> Bool {
            !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) }
        }

        mutating func sync(_ journal: FileHandle) throws(ApplicationFailure) {
            let focused = focusedSerials()
            let holders: [ProcessSerialNumber] = [try focused.front.get(), try focused.keyFocus.get()].compactMap(\.self)
            let running: [ProcessSerialNumber] = NSWorkspace.shared.runningApplications.filter { application in application.activationPolicy != .prohibited && permits(application) }
                .compactMap { application in ProcessSerialNumber(process: application.processIdentifier) }
            let wanted: OrderedDictionary<UInt64, ProcessSerialNumber> = OrderedDictionary((holders + running).map { serial in (serial.number, serial) }) { first, _ in first }
            let removed: OrderedDictionary<UInt64, ProcessSerialNumber> = listed.filter { number, _ in wanted[number] == nil }
            let added: OrderedDictionary<UInt64, ProcessSerialNumber> = wanted.filter { number, _ in listed[number] == nil }
            try ForegroundGrant.add(added.values.elements, to: journal)
            listed.merge(added) { kept, _ in kept }
            listed.removeAll { number, _ in removed[number] != nil }
            try ForegroundGrant.remove(removed.values.elements).removed.get()
        }
    }

    private struct State {
        var journal: FileHandle?
        var waiting: Int = 0
        var held: Held?

        mutating func release(_ hold: UUID) -> Result<Void, ApplicationFailure> {
            guard var releasing = held, let journal, releasing.holds.removeValue(forKey: hold) != nil else { return settle() }
            guard releasing.holds.isEmpty else {
                let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try releasing.sync(journal) }
                held = releasing
                return synced
            }
            held = nil
            NSWorkspace.shared.notificationCenter.removeObserver(releasing.launches)
            let cleared: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try ForegroundGrant.clear(journal) }
            let settled: Result<Void, ApplicationFailure> = settle()
            return releasing.joined.flatMap { _ in cleared }.flatMap { _ in settled }
        }

        private mutating func settle() -> Result<Void, ApplicationFailure> {
            guard held == nil, waiting == 0, let closing = exchange(&journal, with: nil) else { return .success(()) }
            return Result { () throws(ApplicationFailure) in
                do { try closing.close() } catch { throw ApplicationFailure(subject: ForegroundGrant.path, cause: error) }
            }
        }
    }

    static let shared = ForegroundGrant()
    private static let path: String = URL.temporaryDirectory.appending(component: String(reflecting: ForegroundGrant.self)).path(percentEncoded: false)
    private let state: Mutex<State> = Mutex(State())

    private init() {}

    // --- [HOLDS]

    package static func recover() throws(ApplicationFailure) {
        do throws(ApplicationFailure) { try clear(try open([.exclusiveLock, .nonBlocking])) } catch  where error.reason == .system(.wouldBlock) {}
    }

    func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool,
        _ body: () async throws(Failure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Result<Value, Failure>, released: ApplicationFailure?) {
        let focused = WindowServerConnection.focusedProcesses()
        let front: pid_t? = try focused.front.get()
        let keyFocus: pid_t? = try focused.keyFocus.get()
        let holders: [NSRunningApplication] = [front, keyFocus].compactMap { process in process.flatMap(NSRunningApplication.init(processIdentifier:)) }
        guard !holders.contains(where: target) else { return (await Result { () async throws(Failure) -> Value in try await body() }, nil) }
        let id = UUID()
        let journal: FileHandle = try state.withLock { (state: inout State) throws(ApplicationFailure) -> FileHandle in
            let journal: FileHandle = if let journal = state.journal { journal } else { try Self.open([]) }
            state.journal = journal
            state.waiting += 1
            return journal
        }
        let locked: Result<Void, ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
            do throws(Errno) { try await FileDescriptor(rawValue: journal.fileDescriptor).lock(.exclusive) } catch {
                throw ApplicationFailure(subject: Self.path, reason: error == .canceled ? .cancelled : .system(error))
            }
        }
        try state.withLock { (state: inout State) throws(ApplicationFailure) in
            state.waiting -= 1
            do throws(ApplicationFailure) {
                try locked.get()
                if state.held == nil {
                    try Self.clear(journal)
                    let listed: Int = try Self.entries()
                    guard listed == 0 else { throw ApplicationFailure(subject: "permitted front list", reason: .frontListHeld(entries: listed)) }
                    state.held = Held()
                }
                state.held?.holds[id] = (target, [])
                try state.held?.sync(journal)
            } catch {
                throw if case .failure(let unreleased) = state.release(id) { ApplicationFailure(subject: "permitted front list", reason: .attempts([error, unreleased])) } else { error }
            }
        }
        let value: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in try await body() }
        let released: ApplicationFailure? = state.withLock { (state: inout State) -> ApplicationFailure? in
            if case .failure(let unreleased) = state.release(id) { unreleased } else { nil }
        }
        return (value, released)
    }

    func permit(_ process: pid_t) -> Result<Void, ApplicationFailure> {
        state.withLock { (state: inout State) -> Result<Void, ApplicationFailure> in
            guard var permitting = state.held, let journal = state.journal else { return .success(()) }
            permitting.holds = permitting.holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
            let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try permitting.sync(journal) }
            state.held = permitting
            return synced
        }
    }

    // --- [JOURNAL]

    private static func entries() throws(ApplicationFailure) -> Int {
        switch _LSCopyMetaApplicationInformationItem(.default, _kLSPermittedFrontASNsArrayKey) {
            case nil: return 0
            case let listed as [AnyObject]: return listed.count
            case let other?:
                let mismatch = DecodingError.typeMismatch([AnyObject].self, DecodingError.Context(codingPath: [], debugDescription: CFCopyTypeIDDescription(CFGetTypeID(other)) as String))
                throw ApplicationFailure(subject: "permitted front list", cause: mismatch)
        }
    }

    private static func open(_ options: FileDescriptor.OpenOptions) throws(ApplicationFailure) -> FileHandle {
        do {
            let descriptor = try FileDescriptor.open(FilePath(path), .readWrite, options: options.union([.create, .append, .closeOnExec]), permissions: .ownerReadWrite)
            return FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true)
        } catch {
            throw ApplicationFailure(subject: path, cause: error)
        }
    }

    private static func add(_ serials: [ProcessSerialNumber], to journal: FileHandle) throws(ApplicationFailure) {
        try append(serials, to: journal)
        for var serial in serials {
            let answer: CGError = unsafe SLPSAddToPermittedFrontPSNList(&serial)
            guard answer == .success else { throw ApplicationFailure(subject: "permitted front add of serial \(serial.number)", reason: .windowServer(answer)) }
        }
    }

    private static func remove(_ serials: [ProcessSerialNumber]) -> (kept: [ProcessSerialNumber], removed: Result<Void, ApplicationFailure>) {
        let refusals: [(serial: ProcessSerialNumber, answer: CGError)] = serials.compactMap { serial in
            var removing: ProcessSerialNumber = serial
            let answer: CGError = unsafe SLPSRemoveFromPermittedFrontPSNList(&removing)
            return answer == .success ? nil : (serial, answer)
        }
        let removed: Result<Void, ApplicationFailure> =
            refusals.first.map { refusal -> Result<Void, ApplicationFailure> in
                .failure(ApplicationFailure(subject: "permitted front remove of serial \(refusal.serial.number)", reason: .windowServer(refusal.answer)))
            } ?? .success(())
        return (refusals.map(\.serial), removed)
    }

    private static func append(_ serials: [ProcessSerialNumber], to journal: FileHandle) throws(ApplicationFailure) {
        let stride: Int = MemoryLayout<ProcessSerialNumber>.stride
        let word: Int = MemoryLayout<UInt32>.size
        var journaled = Data(count: serials.count * stride)
        var bytes = journaled.mutableBytes
        for (index, serial) in serials.enumerated() {
            bytes.storeBytes(of: serial.highLongOfPSN, toByteOffset: index * stride, as: UInt32.self)
            bytes.storeBytes(of: serial.lowLongOfPSN, toByteOffset: index * stride + word, as: UInt32.self)
        }
        do { try journal.write(contentsOf: journaled) } catch { throw ApplicationFailure(subject: path, reason: .foundation(error as NSError)) }
    }

    private static func clear(_ journal: FileHandle) throws(ApplicationFailure) {
        let journaled: Data
        do {
            try journal.seek(toOffset: 0)
            journaled = try journal.readToEnd() ?? Data()
        } catch {
            throw ApplicationFailure(subject: path, reason: .foundation(error as NSError))
        }
        let stride: Int = MemoryLayout<ProcessSerialNumber>.stride
        let word: Int = MemoryLayout<UInt32>.size
        let recorded: [ProcessSerialNumber] = (0..<journaled.count / stride).map { index in
            ProcessSerialNumber(
                highLongOfPSN: journaled.bytes.load(fromByteOffset: index * stride, as: UInt32.self),
                lowLongOfPSN: journaled.bytes.load(fromByteOffset: index * stride + word, as: UInt32.self),
            )
        }
        let serials: OrderedDictionary<UInt64, ProcessSerialNumber> = OrderedDictionary(recorded.reversed().map { serial in (serial.number, serial) }) { first, _ in first }
        let (last, unordered): (UInt64?, ApplicationFailure?) =
            switch focusedSerials().front {
                case .success(let serial): (serial?.number, nil)
                case .failure(let failure): (nil, failure)
            }
        let ordered: [ProcessSerialNumber] = serials.filter { number, _ in number != last }.values.elements + serials.filter { number, _ in number == last }.values.elements
        let removal: (kept: [ProcessSerialNumber], removed: Result<Void, ApplicationFailure>) = remove(ordered)
        do { try journal.truncate(atOffset: 0) } catch { throw ApplicationFailure(subject: path, reason: .foundation(error as NSError)) }
        try append(removal.kept, to: journal)
        let unremoved: ApplicationFailure? =
            switch removal.removed {
                case .success: nil
                case .failure(let failure): failure
            }
        let failures: [ApplicationFailure] = [unremoved, unordered].compactMap(\.self)
        switch failures.count {
            case 0: return
            case 1: throw failures[0]
            default: throw ApplicationFailure(subject: "permitted front list", reason: .attempts(failures))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func pendingEventAge(of serial: ProcessSerialNumber) throws(ApplicationFailure) -> Duration? {
    var (serial, seconds, flags): (ProcessSerialNumber, Double, SLSApplicationResponsiveness) = (serial, 0, [])
    let answer: CGError = unsafe SLSEventAppUnresponsiveStatus(SLSMainConnectionID(), &serial, &seconds, &flags)
    guard answer == .success else { throw ApplicationFailure(subject: "unresponsive status of serial \(serial.number)", reason: .windowServer(answer)) }
    return flags.contains(.unresponsive) ? .seconds(seconds) : nil
}

func responsibleProcess(of process: pid_t) throws(ApplicationFailure) -> pid_t? {
    do throws(Errno) {
        return try ProcessInstance.responsible(for: process)
    } catch  where [Errno.noSuchProcess, .notPermitted].contains(error) {
        return nil
    } catch {
        throw ApplicationFailure(subject: "responsible process of \(process)", reason: .system(error))
    }
}

private func present<Value>(_ answer: CGError, _ value: Value, subject: @autoclosure () -> String) throws(ApplicationFailure) -> Value? {
    switch (answer, answer.rawValue) {
        case (.success, _): value
        case (.invalidConnection, _), (_, Int32(procNotFound)): nil
        case (_, _): throw ApplicationFailure(subject: subject(), reason: .windowServer(answer))
    }
}

private func focusedSerials() -> (front: Result<ProcessSerialNumber?, ApplicationFailure>, keyFocus: Result<ProcessSerialNumber?, ApplicationFailure>) {
    var (front, keyFocus, flag): (ProcessSerialNumber, ProcessSerialNumber, UInt8) = (ProcessSerialNumber(), ProcessSerialNumber(), 0)
    let answers: (front: CGError, keyFocus: CGError) = unsafe (SLPSGetFrontProcess(&front), SLPSGetKeyFocusProcess(&keyFocus, &flag))
    return (
        Result { () throws(ApplicationFailure) in try present(answers.front, front, subject: "front process") },
        Result { () throws(ApplicationFailure) in try present(answers.keyFocus, keyFocus, subject: "key-focus process") },
    )
}
