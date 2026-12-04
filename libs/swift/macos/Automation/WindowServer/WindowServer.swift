package import AppKit
import CAutomation
import CDarwin
package import Darwin
import Files
import Foundation
import OrderedCollections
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

    fileprivate static let byWire: [SLSWindowNotification: Self] = Dictionary(uniqueKeysWithValues: allCases.compactMap { notification in notification.wire.map { wire in (wire, notification) } })
    fileprivate static let windowed: Set<WindowNotification> = [.created, .destroyed, .moved, .resized, .reordered, .shown, .hidden, .addedToSpace, .removedFromSpace]

    fileprivate var wire: SLSWindowNotification? {
        switch self {
            case .created: .windowCreated
            case .destroyed: .windowDestroyed
            case .moved: .windowMoved
            case .resized: .windowResized
            case .reordered: .windowReordered
            case .shown: .windowShown
            case .hidden: .windowHidden
            case .addedToSpace: .windowAddedToSpace
            case .removedFromSpace: .windowRemovedFromSpace
            case .activeSpaceChanged: .activeSpaceChanged
            case .appUnresponsive: .applicationUnresponsive
            case .appResponsive: .applicationResponsive
            case .secureInputEnabled: .secureInputEnabled
            case .secureInputDisabled: .secureInputDisabled
            case .levelChanged: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

extension ProcessSerialNumber {
    fileprivate var number: UInt64 { UInt64(highLongOfPSN) << 32 | UInt64(lowLongOfPSN) }

    fileprivate var applicationName: String {
        processOfSerial(self).flatMap { pid in processName(of: pid) } ?? "process"
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

extension ApplicationFailure {
    fileprivate init(_ answer: CGError, subject: String) {
        self.init(subject: subject, reason: .windowServer(answer))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class PermittedFrontList: Sendable {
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
                PermittedFrontList.shared.held.withLock { (held: inout Self?) in
                    guard let joining = held, joining.permits(application), joining.listed[serial.number] == nil else { return }
                    let added: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try PermittedFrontList.add([serial], to: joining.journal) }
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
                .compactMap { application in
                    let found = wsTarget(pid: application.processIdentifier, resolveVersion: false)
                    return found.found != 0 ? found.serial : nil
                }
            let wanted: OrderedDictionary<UInt64, ProcessSerialNumber> = OrderedDictionary((holders + running).map { serial in (serial.number, serial) }) { first, _ in first }
            let removed: OrderedDictionary<UInt64, ProcessSerialNumber> = listed.filter { number, _ in wanted[number] == nil }
            let added: OrderedDictionary<UInt64, ProcessSerialNumber> = wanted.filter { number, _ in listed[number] == nil }
            try PermittedFrontList.add(added.values.elements, to: journal)
            listed.merge(added) { kept, _ in kept }
            listed.removeAll { number, _ in removed[number] != nil }
            try PermittedFrontList.remove(removed.values.elements).removed.get()
        }
    }

    package static let shared = PermittedFrontList()
    private static let path: String = URL.temporaryDirectory.appending(component: String(reflecting: PermittedFrontList.self)).path(percentEncoded: false)
    private let held: Mutex<Held?> = Mutex(nil)

    private init() {}

    package static var entries: Int { Int(wsPermittedFrontCount()) }

    package static func recover() throws(ApplicationFailure) {
        do throws(ApplicationFailure) { try clear(try open([.exclusiveLock, .nonBlocking])) } catch  where error.reason == .system(.wouldBlock) {}
    }

    package func holding<Value, Failure: Error>(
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
        let listed: Int = entries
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
        for serial in serials {
            let answer: CGError = wsPermittedFrontAdd(serial)
            guard answer == .success else { throw ApplicationFailure(answer, subject: "permitted front add \(serial.applicationName)") }
        }
    }

    private static func remove(_ serials: [ProcessSerialNumber]) -> (kept: [ProcessSerialNumber], removed: Result<Void, ApplicationFailure>) {
        let refusals: [(serial: ProcessSerialNumber, answer: CGError)] = serials.compactMap { serial in
            let answer: CGError = wsPermittedFrontRemove(serial)
            return answer == .success ? nil : (serial, answer)
        }
        let removed: Result<Void, ApplicationFailure> =
            refusals.first.map { refusal -> Result<Void, ApplicationFailure> in
                .failure(ApplicationFailure(refusal.answer, subject: "permitted front remove \(refusal.serial.applicationName)"))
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
        let focused = wsFocusedProcesses()
        let stride: Int = MemoryLayout<ProcessSerialNumber>.stride
        let word: Int = MemoryLayout<UInt32>.size
        let recorded: [ProcessSerialNumber] = (0..<journaled.count / stride).map { index in
            ProcessSerialNumber(
                highLongOfPSN: journaled.bytes.load(fromByteOffset: index * stride, as: UInt32.self),
                lowLongOfPSN: journaled.bytes.load(fromByteOffset: index * stride + word, as: UInt32.self),
            )
        }
        let serials: OrderedDictionary<UInt64, ProcessSerialNumber> = OrderedDictionary(recorded.reversed().map { serial in (serial.number, serial) }) { first, _ in first }
        let last: UInt64? = focused.flags.contains(.hasFrontSerial) ? focused.frontSerial.number : nil
        let ordered: [ProcessSerialNumber] = serials.filter { number, _ in number != last }.values.elements + serials.filter { number, _ in number == last }.values.elements
        let removal: (kept: [ProcessSerialNumber], removed: Result<Void, ApplicationFailure>) = remove(ordered)
        do { try journal.truncate(atOffset: 0) } catch { throw ApplicationFailure(subject: path, reason: .foundation(error as NSError)) }
        try append(removal.kept, to: journal)
        try removal.removed.get()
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

        mutating func request(on observer: WindowObserver) {
            let rows: [InstanceState.Window] = (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(InstanceState.Window.init(row:))
            owners = Dictionary(rows.map { row in (row.number, row.owner) }) { first, _ in first }
            let windows: [NSNumber] = owners.keys.map { number in NSNumber(value: number) }
            let answer: CGError = observer.requestWindows(windows)
            let answered: Result<Void, ApplicationFailure> =
                answer == .success ? .success(()) : .failure(ApplicationFailure(subject: "window notifications", reason: .windowServer(answer)))
            guard case .success = exchange(&requested, with: answered), case .failure(let failure) = answered else { return }
            for subscriber in subscribers.values where !subscriber.notifications.isDisjoint(with: WindowNotification.windowed) { subscriber.continuation.yield(.failure(failure)) }
        }
    }

    private final class State: Sendable {
        let held: Mutex<Held> = Mutex(Held())
        let observer: Mutex<WeakObserver> = Mutex(WeakObserver(value: nil))
    }

    private struct WeakObserver: Sendable {
        weak var value: WindowObserver?
    }

    private let state = State()
    private let observer: WindowObserver

    init() throws(ApplicationFailure) {
        let state = self.state
        let types: [NSNumber] = WindowNotification.byWire.keys.map { wire in NSNumber(value: wire.rawValue) }
        let created = WindowObserver(notifications: types) { event in
            guard let notification = WindowNotification.byWire[event.type] else { return }
            let window: CGWindowID? = event.fields.contains(.hasWindow) ? event.window : nil
            let addressed: pid_t? = event.fields.contains(.hasOwner) ? event.owner : nil
            let space: UInt64? = event.fields.contains(.hasSpace) ? event.space : nil
            state.held.withLock { held in
                if notification == .created, let window, held.owners[window] == nil, let observer = state.observer.withLock({ box in box.value }) { held.request(on: observer) }
                let owner: pid_t? = addressed ?? window.flatMap { window in held.owners[window] }
                let responsible: pid_t? = owner.map(processResponsiblePID)
                let broadcast: Bool = window == nil && addressed == nil
                let reached = held.subscribers.values.filter { subscriber in
                    subscriber.notifications.contains(notification) && (broadcast || subscriber.owner.map { process in process == owner || process == responsible } != false)
                }
                for subscriber in reached { subscriber.continuation.yield(.success(Notice(notification: notification, window: window, owner: owner, space: space))) }
            }
        }
        guard created.status == .success else { throw ApplicationFailure(subject: "window server notices", reason: .windowServer(created.status)) }
        state.observer.withLock { box in box.value = created }
        observer = created
    }

    deinit {
        let ending: [AsyncStream<Result<Notice, ApplicationFailure>>.Continuation] = state.held.withLock { held in held.subscribers.values.map(\.continuation) }
        for subscriber in ending { subscriber.finish() }
        observer.invalidate()
    }

    static func focusedProcesses() -> (front: Result<pid_t?, ApplicationFailure>, keyFocus: Result<pid_t?, ApplicationFailure>) {
        let focused = wsFocusedProcesses()
        return (
            classifyFocus(focused.frontError, value: focused.flags.contains(.hasFrontPID) ? focused.frontPID : nil, subject: "front process"),
            classifyFocus(focused.keyError, value: focused.flags.contains(.hasKeyPID) ? focused.keyPID : nil, subject: "key-focus process"),
        )
    }

    func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<Notice, ApplicationFailure>> {
        let (stream, continuation) = AsyncStream<Result<Notice, ApplicationFailure>>.makeStream()
        let id = UUID()
        continuation.onTermination = { [state] _ in state.held.withLock { held in held.subscribers[id] = nil } }
        let windowed: Bool = !notifications.isDisjoint(with: WindowNotification.windowed)
        state.held.withLock { held in
            if windowed { held.request(on: observer) }
            held.subscribers[id] = (notifications, owner, continuation)
            if windowed, case .failure(let failure) = held.requested { continuation.yield(.failure(failure)) }
        }
        return stream
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func pendingEventAge(of serial: ProcessSerialNumber) throws(ApplicationFailure) -> Duration? {
    let status = wsUnresponsiveStatus(of: serial)
    guard status.error == .success else { throw ApplicationFailure(subject: "unresponsive status", reason: .windowServer(status.error)) }
    return status.flags == 0 ? nil : .seconds(status.seconds)
}

private func classifyFocus<Value>(_ error: CGError, value: Value?, subject: String) -> Result<Value?, ApplicationFailure> {
    switch (error, error.rawValue) {
        case (.success, _): .success(value)
        case (_, Int32(procNotFound)): .success(nil)
        case (_, _): .failure(ApplicationFailure(error, subject: subject))
    }
}

private func focusedSerials() -> (front: Result<ProcessSerialNumber?, ApplicationFailure>, keyFocus: Result<ProcessSerialNumber?, ApplicationFailure>) {
    let focused = wsFocusedProcesses()
    return (
        classifyFocus(focused.frontError, value: focused.flags.contains(.hasFrontSerial) ? focused.frontSerial : nil, subject: "front process"),
        classifyFocus(focused.keyError, value: focused.flags.contains(.hasKeySerial) ? focused.keySerial : nil, subject: "key-focus process"),
    )
}

private func processOfSerial(_ serial: ProcessSerialNumber) -> pid_t? {
    let resolved = wsPID(of: serial)
    return resolved.error == .success ? resolved.pid : nil
}
