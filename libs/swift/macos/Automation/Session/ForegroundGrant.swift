import AppKit
import Applications
import CasePathsCore
import CoreGraphics
import Dispatch
import Encoding
import Files
import Foundation
import OrderedCollections
import PrivateSPI.LaunchServices
import PrivateSPI.SkyLightProcesses
import PrivateSPI.SkyLightSession
import Processes
import Synchronization
import System
import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct ProcessSerial: Hashable, Sendable {
    let number: UInt64

    var high: UInt32 { UInt32(number >> 32) }
    var low: UInt32 { UInt32(truncatingIfNeeded: number) }

    init(number: UInt64) {
        self.number = number
    }

    init(high: UInt32, low: UInt32) {
        number = UInt64(high) << 32 | UInt64(low)
    }

    init?(process: pid_t) {
        var value: UInt64 = 0
        guard unsafe rasm_sls_pid_psn_get(process, &value) else { return nil }
        number = value
    }

    func owner() throws(AutomationError) -> (process: pid_t, version: UInt32)? {
        var connection: Int32 = 0
        let status = unsafe rasm_sls_connection_id_for_psn_get(rasm_sls_main_connection_get(), number, &connection)
        guard let matched = try Self.present(status, connection, subject: "connection of serial \(number)") else { return nil }
        var (pid, version): (Int32, UInt32) = (0, 0)
        let answer = unsafe rasm_sls_connection_pid_version_get(matched, &pid, &version)
        return try Self.present(answer, (pid, version), subject: "owner of connection \(matched)")
    }

    func pendingEventAge() throws(AutomationError) -> Duration? {
        var (seconds, rawFlags): (Double, UInt32) = (0, 0)
        let status = unsafe rasm_sls_app_unresponsive_status_get(rasm_sls_main_connection_get(), number, &seconds, &rawFlags)
        let answer = CGError(rawValue: status) ?? .failure
        guard answer == .success else { throw AutomationError(answer, subject: "unresponsive status of serial \(number)") }
        return SLSApplicationResponsiveness(rawValue: rawFlags).contains(.unresponsive) ? .seconds(seconds) : nil
    }

    static func frontSerial() -> Result<Self?, AutomationError> {
        querySerial(subject: "front process") { serial in unsafe rasm_sls_front_psn_get(&serial) }
    }

    static func keyFocusSerial() -> Result<Self?, AutomationError> {
        var flag: UInt8 = 0
        return querySerial(subject: "key-focus process") { serial in unsafe rasm_sls_key_focus_psn_get(&serial, &flag) }
    }

    static func frontProcess() throws(AutomationError) -> pid_t? {
        try frontSerial().get()?.owner()?.process
    }

    static func keyFocusProcess() throws(AutomationError) -> pid_t? {
        try keyFocusSerial().get()?.owner()?.process
    }

    private static func querySerial(subject: String, _ read: (inout UInt64) -> Int32) -> Result<Self?, AutomationError> {
        var serial: UInt64 = 0
        let answer = read(&serial)
        return Result { () throws(AutomationError) in try present(answer, Self(number: serial), subject: subject) }
    }

    private static func present<Value>(_ rawStatus: Int32, _ value: Value, subject: String) throws(AutomationError) -> Value? {
        let answer = CGError(rawValue: rawStatus) ?? .failure
        return switch answer {
            case .success: value
            case .invalidContext: nil
            default: throw AutomationError(answer, subject: subject)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package actor ForegroundGrant {
    // --- [TYPES]

    private struct Held {
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedDictionary<UInt64, ProcessSerial> = [:]
        var joined: Result<Void, AutomationError> = .success(())
        let launches: any NSObjectProtocol

        func permits(_ application: NSRunningApplication) -> Bool {
            !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) }
        }

        mutating func sync(_ journal: FileDescriptor) throws(AutomationError) {
            let holders: [ProcessSerial] = [try ProcessSerial.frontSerial().get(), try ProcessSerial.keyFocusSerial().get()].compactMap(\.self)
            let apps: [RunningApplication] =
                switch Result(catching: { () throws(ApplicationError) in
                    try RunningApplication.all { application in application.activationPolicy != .prohibited && permits(application) }
                }) {
                    case .success(let apps): apps
                    case .failure(let error): throw AutomationError(error)
                }
            let running: [ProcessSerial] = apps.compactMap { app in ProcessSerial(process: app.process.pid) }
            let wanted: OrderedDictionary<UInt64, ProcessSerial> = OrderedDictionary((holders + running).map { serial in (serial.number, serial) }) { first, _ in first }
            let removed: OrderedDictionary<UInt64, ProcessSerial> = listed.filter { number, _ in wanted[number] == nil }
            let added: OrderedDictionary<UInt64, ProcessSerial> = wanted.filter { number, _ in listed[number] == nil }
            let addedResult = ForegroundGrant.add(added.values.elements, to: journal)
            listed.merge(addedResult.added.map { serial in (serial.number, serial) }) { _, newest in newest }
            try addedResult.result.get()
            let removal = ForegroundGrant.remove(removed.values.elements)
            let keptNumbers: Set<UInt64> = Set(removal.kept.map(\.number))
            listed.removeAll { number, _ in removed[number] != nil && !keptNumbers.contains(number) }
            try removal.removed.get()
        }
    }

    // --- [STATE]

    static let shared = ForegroundGrant()
    private static let path: String = URL.temporaryDirectory.appending(component: String(reflecting: ForegroundGrant.self)).path(percentEncoded: false)

    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundGrant.self))
    private var journal: FileDescriptor?
    private var held: Held?
    private var locking = false
    private let waiters = Mutex<OrderedDictionary<UUID, AsyncStream<Void>.Continuation>>([:])

    package nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe queue.asUnownedSerialExecutor()
    }

    private init() {}

    // --- [OPERATIONS]

    package static func recover() throws(AutomationError) {
        let opened = try open([.exclusiveLock, .nonBlocking])
        let cleared: Result<Void, AutomationError> = Result { () throws(AutomationError) in
            do throws(AutomationError) {
                try clear(opened)
            } catch  where error.reason == .system(.wouldBlock) {
                return
            }
        }
        let closed: Result<Void, AutomationError> = Result { () throws(Errno) in try opened.closeTyped() }
            .mapError { error in AutomationError(subject: path, reason: .system(error)) }
        switch (cleared, closed) {
            case (.success, .success): return
            case (.failure(let first), .failure(let second)): throw AutomationError(subject: path, reason: .attempts([first, second]))
            case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
        }
    }

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool,
        _ body: () async throws(Failure) -> Value,
    ) async throws(AutomationError) -> (value: Result<Value, Failure>, released: AutomationError?) {
        let front: pid_t? = try ProcessSerial.frontProcess()
        let keyFocus: pid_t? = try ProcessSerial.keyFocusProcess()
        let holders: [NSRunningApplication] = [front, keyFocus].compactMap { process in process.flatMap(NSRunningApplication.init(processIdentifier:)) }
        guard !holders.contains(where: target) else {
            return (await Result { () async throws(Failure) -> Value in try await body() }, nil)
        }
        let id: UUID = try await acquire(excluding: target)
        let value: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in try await body() }
        let released: AutomationError? =
            switch await release(id) {
                case .success: nil
                case .failure(let error): error
            }
        return (value, released)
    }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(AutomationError) -> UUID {
        let id = UUID()
        while locking {
            try await waitForTurn()
        }
        if Task.isCancelled {
            wakeWaiters()
            throw AutomationError(subject: Self.path, reason: .cancelled)
        }
        if held == nil {
            locking = true
            let opened: FileDescriptor =
                switch Result(catching: { () throws(AutomationError) in try Self.open([]) }) {
                    case .success(let descriptor): descriptor
                    case .failure(let error):
                        locking = false
                        wakeWaiters()
                        throw error
                }
            let acquired: Result<Void, AutomationError> = await Result { () async throws(AutomationError) in
                do throws(Errno) {
                    try await opened.lock(.exclusive)
                } catch {
                    throw AutomationError(subject: Self.path, reason: error == .canceled ? .cancelled : .system(error))
                }
                guard !Task.isCancelled else { throw AutomationError(subject: Self.path, reason: .cancelled) }
                try Self.clear(opened)
                let listed: Int = try Self.entries()
                guard listed == 0 else { throw AutomationError(subject: "permitted front list", reason: .frontListHeld(entries: listed)) }
            }
            locking = false
            switch acquired {
                case .success:
                    journal = opened
                    held = startHeld()
                    wakeWaiters()
                case .failure(let failure):
                    let closed: Result<Void, AutomationError> = Result { () throws(Errno) in try opened.closeTyped() }
                        .mapError { error in AutomationError(subject: Self.path, reason: .system(error)) }
                    wakeWaiters()
                    if case .failure(let unclosed) = closed {
                        throw AutomationError(subject: "permitted front list", reason: .attempts([failure, unclosed]))
                    }
                    throw failure
            }
        }
        guard let journal else { throw AutomationError(subject: Self.path, reason: .refused) }
        held?.holds[id] = (target, [])
        do throws(AutomationError) {
            try held?.sync(journal)
        } catch {
            if case .failure(let unreleased) = release(id) {
                throw AutomationError(subject: "permitted front list", reason: .attempts([error, unreleased]))
            }
            throw error
        }
        return id
    }

    private func waitForTurn() async throws(AutomationError) {
        let id = UUID()
        let (turns, turn) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        turn.onTermination = { [weak self] _ in
            _ = self?.waiters.withLock { waiters in waiters.removeValue(forKey: id) }
        }
        waiters.withLock { waiters in waiters[id] = turn }
        let woken: Void? = await turns.first { _ in true }
        if woken == nil {
            if !locking { wakeWaiters() }
            throw AutomationError(subject: Self.path, reason: .cancelled)
        }
    }

    private func wakeWaiters() {
        if held != nil {
            let pending = waiters.withLock { waiters in exchange(&waiters, with: [:]) }
            for waiter in pending.values {
                waiter.yield()
                waiter.finish()
            }
        } else if let waiter = waiters.withLock({ waiters in waiters.keys.first.flatMap { key in waiters.removeValue(forKey: key) } }) {
            waiter.yield()
            waiter.finish()
        }
    }

    func permit(_ process: pid_t) -> Result<Void, AutomationError> {
        guard var permitting = held, let journal else { return .success(()) }
        permitting.holds = permitting.holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
        let synced: Result<Void, AutomationError> = Result { () throws(AutomationError) in try permitting.sync(journal) }
        held = permitting
        return synced
    }

    private func startHeld() -> Held {
        let highKey = rasm_sls_app_psn_high_key_get() as String
        let lowKey = rasm_sls_app_psn_low_key_get() as String
        let observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { [weak self] notification in
            let high = notification.userInfo?[highKey] as? UInt32
            let low = notification.userInfo?[lowKey] as? UInt32
            guard let self, let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let high, let low else { return }
            let serial = ProcessSerial(high: high, low: low)
            Task { await self.recordLaunch(application: application, serial: serial) }
        }
        return Held(launches: observer)
    }

    private func recordLaunch(application: NSRunningApplication, serial: ProcessSerial) {
        guard var joining = held, let journal, joining.permits(application), joining.listed[serial.number] == nil else { return }
        let outcome = Self.add([serial], to: journal)
        joining.listed.merge(outcome.added.map { added in (added.number, added) }) { _, newest in newest }
        joining.joined = joining.joined.flatMap { _ in outcome.result }
        held = joining
    }

    private func release(_ hold: UUID) -> Result<Void, AutomationError> {
        guard var releasing = held, let journal, releasing.holds.removeValue(forKey: hold) != nil else { return .success(()) }
        guard releasing.holds.isEmpty else {
            let synced: Result<Void, AutomationError> = Result { () throws(AutomationError) in try releasing.sync(journal) }
            held = releasing
            return synced
        }
        held = nil
        NSWorkspace.shared.notificationCenter.removeObserver(releasing.launches)
        let cleared: Result<Void, AutomationError> = Result { () throws(AutomationError) in try Self.clear(journal) }
        let settled: Result<Void, AutomationError> = settle()
        return releasing.joined.flatMap { _ in cleared }.flatMap { _ in settled }
    }

    private func settle() -> Result<Void, AutomationError> {
        guard held == nil, let closing = exchange(&journal, with: nil) else { return .success(()) }
        return Result { () throws(Errno) in try closing.closeTyped() }
            .mapError { error in AutomationError(subject: Self.path, reason: .system(error)) }
    }

    // --- [JOURNAL]

    private static func entries() throws(AutomationError) -> Int {
        switch rasm_ls_permitted_front_asns_copy() {
            case nil: return 0
            case let listed as [AnyObject]: return listed.count
            case let other?:
                let mismatch = DecodingError.typeMismatch([AnyObject].self, DecodingError.Context(codingPath: [], debugDescription: CFCopyTypeIDDescription(CFGetTypeID(other)) as String))
                throw AutomationError(subject: "permitted front list", cause: mismatch)
        }
    }

    private static func open(_ options: FileDescriptor.OpenOptions) throws(AutomationError) -> FileDescriptor {
        do {
            return try FileDescriptor.open(FilePath(path), .readWrite, options: options.union([.create, .append, .closeOnExec]), permissions: .ownerReadWrite)
        } catch {
            throw AutomationError(subject: path, cause: error)
        }
    }

    private static func add(_ serials: [ProcessSerial], to journal: FileDescriptor) -> (added: [ProcessSerial], result: Result<Void, AutomationError>) {
        guard !serials.isEmpty else { return ([], .success(())) }
        do throws(AutomationError) {
            try append(serials, to: journal)
        } catch {
            return ([], .failure(error))
        }
        let steps = Array(
            sequence(state: (index: serials.startIndex, failed: false)) { state -> Result<ProcessSerial, AutomationError>? in
                guard !state.failed, state.index < serials.endIndex else { return nil }
                let serial = serials[state.index]
                state.index += 1
                let answer = CGError(rawValue: rasm_sls_front_psn_add(serial.number)) ?? .failure
                guard answer == .success else {
                    state.failed = true
                    return .failure(AutomationError(answer, subject: "permitted front add of serial \(serial.number)"))
                }
                return .success(serial)
            }
        )
        let added: [ProcessSerial] = steps.compactMap { step in step[case: \.success] }
        let error: AutomationError? = steps.compactMap { step in step[case: \.failure] }.first
        return (added, error.map(Result.failure) ?? .success(()))
    }

    private static func remove(_ serials: [ProcessSerial]) -> (kept: [ProcessSerial], removed: Result<Void, AutomationError>) {
        guard !serials.isEmpty else { return ([], .success(())) }
        let refusals: [(serial: ProcessSerial, answer: CGError)] = serials.compactMap { serial in
            let answer = CGError(rawValue: rasm_sls_front_psn_remove(serial.number)) ?? .failure
            return answer == .success ? nil : (serial, answer)
        }
        let removed: Result<Void, AutomationError> =
            refusals.first.map { refusal -> Result<Void, AutomationError> in
                .failure(AutomationError(refusal.answer, subject: "permitted front remove of serial \(refusal.serial.number)"))
            } ?? .success(())
        return (refusals.map(\.serial), removed)
    }

    private static func append(_ serials: [ProcessSerial], to journal: FileDescriptor) throws(AutomationError) {
        guard !serials.isEmpty else { return }
        let journaled = serials.map(\.number).withUnsafeBytes { raw in unsafe Data(raw) }
        do {
            _ = try journal.writeAll(journaled)
        } catch {
            throw AutomationError(subject: path, cause: error)
        }
    }

    private static func clear(_ journal: FileDescriptor) throws(AutomationError) {
        let journaled: Data =
            switch Result(catching: { () throws(Errno) -> Data in
                let size = try journal.stat().size
                return try journal.readData(fromAbsoluteOffset: 0, length: Int(size))
            }) {
                case .success(let data): data
                case .failure(let error): throw AutomationError(subject: path, reason: .system(error))
            }
        let stride: Int = MemoryLayout<UInt64>.stride
        let count: Int = journaled.count / stride
        let recorded: [ProcessSerial] = (0..<count).map { index in
            let base: Int = index * stride
            let value: UInt64 = (0..<stride).reduce(0) { accumulated, offset in
                accumulated | (UInt64(journaled[base + offset]) << (offset * 8))
            }
            return ProcessSerial(number: value)
        }
        let serials: OrderedDictionary<UInt64, ProcessSerial> = OrderedDictionary(recorded.reversed().map { serial in (serial.number, serial) }) { first, _ in first }
        let (last, unordered): (UInt64?, AutomationError?) =
            switch ProcessSerial.frontSerial() {
                case .success(let serial): (serial?.number, nil)
                case .failure(let failure): (nil, failure)
            }
        let ordered: [ProcessSerial] = serials.filter { number, _ in number != last }.values.elements + serials.filter { number, _ in number == last }.values.elements
        let removal: (kept: [ProcessSerial], removed: Result<Void, AutomationError>) = remove(ordered)
        guard Darwin.ftruncate(journal.rawValue, 0) == 0 else {
            throw AutomationError(subject: path, reason: .system(Errno(rawValue: errno)))
        }
        try append(removal.kept, to: journal)
        let unremoved: AutomationError? =
            switch removal.removed {
                case .success: nil
                case .failure(let error): error
            }
        if let failure = unordered ?? unremoved {
            throw failure
        }
    }
}
