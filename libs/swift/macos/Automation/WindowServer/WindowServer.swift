import AppKit
@unsafe @preconcurrency import CoreFoundation
import Darwin
import Encoding
import Files
import Foundation
import OrderedCollections
import Processes
import SPI.AppKit
import SPI.CoreGraphics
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
    fileprivate static let windowed: Set<WindowNotification> = [.created, .destroyed, .moved, .resized, .reordered, .shown, .hidden, .addedToSpace, .removedFromSpace]

    fileprivate var wire: (type: SLSWindowNotification, window: Int?, owner: Int?, space: Int?)? {
        let spaceSize: Int = MemoryLayout<UInt64>.size
        let prefixSize: Int = MemoryLayout<(minor: UInt16, major: UInt16, length: UInt32, connection: SLSConnectionID)>.size
        return switch self {
            case .created: (.windowCreated, 0, nil, nil)
            case .destroyed: (.windowDestroyed, 0, nil, nil)
            case .moved: (.windowMoved, 0, nil, nil)
            case .resized: (.windowResized, 0, nil, nil)
            case .reordered: (.windowReordered, 0, nil, nil)
            case .shown: (.windowShown, 0, nil, nil)
            case .hidden: (.windowHidden, 0, nil, nil)
            case .addedToSpace: (.windowAddedToSpace, spaceSize, nil, 0)
            case .removedFromSpace: (.windowRemovedFromSpace, spaceSize, nil, 0)
            case .activeSpaceChanged: (.activeSpaceChanged, nil, nil, nil)
            case .appUnresponsive: (.applicationUnresponsive, nil, prefixSize, nil)
            case .appResponsive: (.applicationResponsive, nil, prefixSize, nil)
            case .secureInputEnabled: (.secureInputEnabled, nil, nil, nil)
            case .secureInputDisabled: (.secureInputDisabled, nil, nil, nil)
            case .levelChanged: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct ManagedDisplay: Equatable, Sendable {
    let display: CGDirectDisplayID?
    let spaces: [UInt64]
    let currentSpace: UInt64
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

package final class ForegroundGrant: Sendable {
    private struct Held {
        let journal: FileHandle
        let launches: any NSObjectProtocol
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedDictionary<UInt64, ProcessSerialNumber> = [:]
        var joined: Result<Void, ApplicationFailure> = .success(())

        init(journal: FileHandle) {
            self.journal = journal
            launches = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { notification in
                let high = notification.userInfo?[kNSApplicationProcessSerialNumberHighKey] as? UInt32
                let low = notification.userInfo?[kNSApplicationProcessSerialNumberLowKey] as? UInt32
                guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let high, let low else { return }
                let serial = ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low)
                ForegroundGrant.shared.held.withLock { (held: inout Self?) in
                    guard let joining = held, joining.permits(application), joining.listed[serial.number] == nil else { return }
                    let added: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try ForegroundGrant.add([serial], to: joining.journal) }
                    held?.listed[serial.number] = serial
                    held?.joined = joining.joined.flatMap { _ in added }
                }
            }
        }

        func permits(_ application: NSRunningApplication) -> Bool {
            !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) }
        }

        mutating func sync() throws(ApplicationFailure) {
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

    static let shared = ForegroundGrant()
    private static let path: String = URL.temporaryDirectory.appending(component: String(reflecting: ForegroundGrant.self)).path(percentEncoded: false)
    private let held: Mutex<Held?> = Mutex(nil)

    private init() {}

    private static func entries() throws(ApplicationFailure) -> Int {
        switch _LSCopyMetaApplicationInformationItem(kLSDefaultSessionID, _kLSPermittedFrontASNsArrayKey) {
            case nil: return 0
            case let listed as [AnyObject]: return listed.count
            case let other?:
                let mismatch = DecodingError.typeMismatch([AnyObject].self, DecodingError.Context(codingPath: [], debugDescription: CFCopyTypeIDDescription(CFGetTypeID(other)) as String))
                throw ApplicationFailure(subject: "permitted front list", cause: mismatch)
        }
    }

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
        let watched: FileHandle = try Self.open([.eventOnly])
        var registered = false
        for await _ in FileEvent.events(of: watched, eventMask: .funlock) {
            registered = try held.withLock { (held: inout Held?) throws(ApplicationFailure) -> Bool in
                if held == nil, let journal = try Self.lock() { held = Held(journal: journal) }
                guard held != nil else { return false }
                held?.holds[id] = (target, [])
                do throws(ApplicationFailure) {
                    try held?.sync()
                } catch {
                    _ = release(id, from: &held)
                    throw error
                }
                return true
            }
            if registered { break }
        }
        guard registered else { throw ApplicationFailure(subject: "permitted front list", reason: .cancelled) }
        let value: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in try await body() }
        let released: ApplicationFailure? =
            switch held.withLock({ (held: inout Held?) -> Result<Void, ApplicationFailure> in release(id, from: &held) }) {
                case .success: nil
                case .failure(let failure): failure
            }
        return (value, released)
    }

    func permit(_ process: pid_t) -> Result<Void, ApplicationFailure> {
        held.withLock { (held: inout Held?) -> Result<Void, ApplicationFailure> in
            guard var permitting = held else { return .success(()) }
            permitting.holds = permitting.holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
            let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try permitting.sync() }
            held = permitting
            return synced
        }
    }

    private func release(_ hold: UUID, from held: inout Held?) -> Result<Void, ApplicationFailure> {
        guard var releasing = held, releasing.holds.removeValue(forKey: hold) != nil else { return .success(()) }
        guard releasing.holds.isEmpty else {
            let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try releasing.sync() }
            held = releasing
            return synced
        }
        held = nil
        NSWorkspace.shared.notificationCenter.removeObserver(releasing.launches)
        let cleared: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try Self.clear(releasing.journal) }
        return releasing.joined.flatMap { _ in cleared }
    }

    private static func lock() throws(ApplicationFailure) -> FileHandle? {
        let journal: FileHandle
        do throws(ApplicationFailure) { journal = try open([.exclusiveLock, .nonBlocking]) } catch  where error.reason == .system(.wouldBlock) { return nil }
        try clear(journal)
        let listed: Int = try entries()
        guard listed == 0 else { throw ApplicationFailure(subject: "permitted front list", reason: .frontListHeld(entries: listed)) }
        return journal
    }

    private static func open(_ options: FileDescriptor.OpenOptions) throws(ApplicationFailure) -> FileHandle {
        do {
            let access: FileDescriptor.AccessMode = options.contains(.eventOnly) ? .readOnly : .readWrite
            let descriptor = try FileDescriptor.open(FilePath(path), access, options: options.union([.create, .append, .closeOnExec]), permissions: .ownerReadWrite)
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

final class WindowServerConnection: Sendable {
    struct Notice: Sendable {
        let notification: WindowNotification
        let window: CGWindowID?
        let owner: pid_t?
        let space: UInt64?
    }

    private struct Held {
        var owners: [CGWindowID: pid_t] = [:]
        var requested: Result<Void, ApplicationFailure> = .success(())
        var subscribers: [UUID: (notifications: Set<WindowNotification>, owner: pid_t?, continuation: AsyncStream<Result<Notice, ApplicationFailure>>.Continuation)] = [:]

        mutating func request(on connection: SLSConnectionID) {
            let rows: [InstanceState.Window] = (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(InstanceState.Window.init(row:))
            owners = Dictionary(rows.map { row in (row.number, row.owner) }) { first, _ in first }
            let windows: [CGWindowID] = Array(owners.keys)
            let answer: CGError = unsafe SLSRequestNotificationsForWindows(connection, windows, Int32(windows.count))
            let answered: Result<Void, ApplicationFailure> =
                answer == .success ? .success(()) : .failure(ApplicationFailure(subject: "window notifications", reason: .windowServer(answer)))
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
            guard let notification = SLSWindowNotification(rawValue: code).flatMap({ type in WindowNotification.byWire[type] }), let wire = notification.wire, let context = unsafe context else {
                return
            }
            let state: State = unsafe Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
            let payload: RawSpan = unsafe UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : length).bytes
            let window: CGWindowID? = payload.loadUnaligned(fromByteOffset: wire.window, as: CGWindowID.self)
            let addressed: pid_t? = payload.loadUnaligned(fromByteOffset: wire.owner, as: pid_t.self)
            let known: pid_t? = state.held.withLock { held in
                if notification == .created, let window, held.owners[window] == nil { held.request(on: state.connection) }
                return window.flatMap { window in held.owners[window] }
            }
            let owner: pid_t? = addressed ?? known
            let responsible: pid_t? = owner.flatMap { (owner: pid_t) -> pid_t? in
                if case .success(let responsible) = Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: owner) }) { responsible } else { nil }
            }
            let broadcast: Bool = window == nil && addressed == nil
            let addressees: [pid_t?] = [nil, owner, responsible]
            let notice = Notice(notification: notification, window: window, owner: owner, space: payload.loadUnaligned(fromByteOffset: wire.space, as: UInt64.self))
            let reached = state.held.withLock { held in
                held.subscribers.values.filter { subscriber in subscriber.notifications.contains(notification) && (broadcast || addressees.contains(subscriber.owner)) }
            }
            for subscriber in reached { subscriber.continuation.yield(.success(notice)) }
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
                SLSReleaseConnection(connection)
                throw ApplicationFailure(subject: subject, reason: listened == .success ? .refused : .windowServer(listened))
            }
            (self.connection, self.port, self.source) = (connection, created, source)
            for wire in WindowNotification.byWire.keys {
                let answer: CGError = unsafe SLSRegisterConnectionNotifyProc(connection, Self.notify, wire.rawValue, Unmanaged.passUnretained(self).toOpaque())
                guard answer == .success else {
                    close()
                    throw ApplicationFailure(subject: subject, reason: .windowServer(answer))
                }
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        func close() {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(port)
            SLSReleaseConnection(connection)
        }
    }

    private let state: State

    init() throws(ApplicationFailure) {
        state = try State()
    }

    deinit {
        let ending: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation] = state.held.withLock { held in held.subscribers.values.map(\.continuation) }
        for subscriber in ending { subscriber.finish() }
        DispatchQueue.main.async { [state] in state.close() }
    }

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

    static func managedDisplaySpaces() throws(ApplicationFailure) -> (displays: [ManagedDisplay], activeSpace: UInt64) {
        let subject: String = "managed display Spaces"
        let connection: SLSConnectionID = SLSMainConnectionID()
        guard connection != 0 else { throw ApplicationFailure(subject: subject, reason: .windowServer(.invalidConnection)) }
        guard let listed = SLSCopyManagedDisplaySpaces(connection) as? [AnyObject] else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let displays: [ManagedDisplay] = try listed.map { (entry: AnyObject) throws(ApplicationFailure) -> ManagedDisplay in
            let fields: [String: Any]? = entry as? [String: Any]
            let spaces: [[String: Any]]? = fields?[kCGSPackagesSpacesKey as String] as? [[String: Any]]
            let ordered: [UInt64]? = spaces?.compactMap { (space: [String: Any]) -> UInt64? in space[kCGSWorkspaceSpaceIDKey as String] as? UInt64 }
            let current: [String: Any]? = fields?[kCGSPackagesCurrentSpaceKey as String] as? [String: Any]
            guard let identifier = fields?[kCGSPackagesDisplayIdentifierKey as String] as? String, let ordered, ordered.count == spaces?.count,
                let currentSpace = current?[kCGSWorkspaceSpaceIDKey as String] as? UInt64
            else {
                throw ApplicationFailure(subject: subject, cause: DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry))))
            }
            let display: CGDirectDisplayID? =
                switch (identifier == kCGSPackagesMainDisplayIdentifier as String, UUID(uuidString: identifier)) {
                    case (true, _): nil
                    case (false, .some): CGDisplayGetDisplayIDFromUUID(CFUUIDCreateFromString(nil, identifier as CFString))
                    case (false, .none): throw ApplicationFailure(subject: subject, cause: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: identifier)))
                }
            guard display != kCGNullDirectDisplay else { throw ApplicationFailure(subject: "display \(identifier)", reason: .absent) }
            return ManagedDisplay(display: display, spaces: ordered, currentSpace: currentSpace)
        }
        return (displays, SLSGetActiveSpace())
    }

    func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<Notice, ApplicationFailure>> {
        let (stream, continuation) = AsyncStream<Result<Notice, ApplicationFailure>>.makeStream()
        let id = UUID()
        continuation.onTermination = { [state] _ in state.held.withLock { held in held.subscribers[id] = nil } }
        let windowed: Bool = !notifications.isDisjoint(with: WindowNotification.windowed)
        state.held.withLock { held in
            if windowed { held.request(on: state.connection) }
            held.subscribers[id] = (notifications, owner, continuation)
            if windowed, case .failure(let failure) = held.requested { continuation.yield(.failure(failure)) }
        }
        return stream
    }

    static func owner(of connection: SLSConnectionID) throws(ApplicationFailure) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        let answer: CGError = unsafe SLSConnectionGetPIDAndVersion(connection, &process, &version)
        return try present(answer, (process, version), subject: "connection \(connection)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func pendingEventAge(of serial: ProcessSerialNumber) throws(ApplicationFailure) -> Duration? {
    var (serial, seconds, flags): (ProcessSerialNumber, Double, SLSApplicationResponsiveness) = (serial, 0, [])
    let answer: CGError = unsafe SLSEventAppUnresponsiveStatus(SLSMainConnectionID(), &serial, &seconds, &flags)
    guard answer == .success else { throw ApplicationFailure(subject: "unresponsive status of serial \(serial.number)", reason: .windowServer(answer)) }
    return flags.contains(.unresponsive) ? .seconds(seconds) : nil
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
