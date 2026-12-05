import AppKit
import Dispatch
import Encoding
import Files
import Foundation
import OrderedCollections
import SPI.AppKit
import SPI.LaunchServices
import SPI.SkyLight
import Synchronization
import System

// --- [SERVICES] ------------------------------------------------------------------------

package actor ForegroundGrant {
    // --- [STATE]

    private struct Held {
        let launches: any NSObjectProtocol
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedDictionary<UInt64, ProcessSerialNumber> = [:]
        var joined: Result<Void, ApplicationFailure> = .success(())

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
            let addedResult = ForegroundGrant.add(added.values.elements, to: journal)
            for serial in addedResult.added { listed[serial.number] = serial }
            try addedResult.result.get()
            let removal = ForegroundGrant.remove(removed.values.elements)
            let keptNumbers: Set<UInt64> = Set(removal.kept.map(\.number))
            listed.removeAll { number, _ in removed[number] != nil && !keptNumbers.contains(number) }
            try removal.removed.get()
        }
    }

    static let shared = ForegroundGrant()
    private static let path: String = URL.temporaryDirectory.appending(component: String(reflecting: ForegroundGrant.self)).path(percentEncoded: false)

    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundGrant.self))
    private let waiters: Mutex<OrderedDictionary<UUID, AsyncStream<Void>.Continuation>> = Mutex([:])
    private var journal: FileHandle?
    private var locking: Bool = false
    private var held: Held?

    private init() {}

    package nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [HOLDS]

    package static func recover() throws(ApplicationFailure) {
        do throws(ApplicationFailure) { try clear(try open([.exclusiveLock, .nonBlocking])) } catch  where error.reason == .system(.wouldBlock) {}
    }

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool,
        _ body: () async throws(Failure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Result<Value, Failure>, released: ApplicationFailure?) {
        let focused = WindowServerConnection.focusedProcesses()
        let front: pid_t? = try focused.front.get()
        let keyFocus: pid_t? = try focused.keyFocus.get()
        let holders: [NSRunningApplication] = [front, keyFocus].compactMap { process in process.flatMap(NSRunningApplication.init(processIdentifier:)) }
        guard !holders.contains(where: target) else { return (await Result { () async throws(Failure) -> Value in try await body() }, nil) }
        let id: UUID = try await acquire(excluding: target)
        let value: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in try await body() }
        let released: ApplicationFailure? = await releaseOutcome(id)
        return (value, released)
    }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(ApplicationFailure) -> UUID {
        let id = UUID()
        while locking {
            try await waitForTurn()
        }
        if Task.isCancelled {
            wakeWaiters()
            throw ApplicationFailure(subject: Self.path, reason: .cancelled)
        }
        if held == nil {
            locking = true
            let opened: FileHandle
            do throws(ApplicationFailure) {
                opened = try Self.open([])
            } catch {
                locking = false
                wakeWaiters()
                throw error
            }
            let acquired: Result<Void, ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
                let descriptor = FileDescriptor(rawValue: opened.fileDescriptor)
                do throws(Errno) {
                    try await descriptor.lock(.exclusive)
                } catch {
                    throw ApplicationFailure(subject: Self.path, reason: error == .canceled ? .cancelled : .system(error))
                }
                guard !Task.isCancelled else { throw ApplicationFailure(subject: Self.path, reason: .cancelled) }
                try Self.clear(opened)
                let listed: Int = try Self.entries()
                guard listed == 0 else { throw ApplicationFailure(subject: "permitted front list", reason: .frontListHeld(entries: listed)) }
            }
            locking = false
            switch acquired {
                case .success:
                    journal = opened
                    held = startHeld()
                    wakeWaiters()
                case .failure(let failure):
                    let closed: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in
                        do { try opened.close() } catch { throw ApplicationFailure(subject: Self.path, cause: error) }
                    }
                    wakeWaiters()
                    if case .failure(let unclosed) = closed {
                        throw ApplicationFailure(subject: "permitted front list", reason: .attempts([failure, unclosed]))
                    }
                    throw failure
            }
        }
        guard let journal else { throw ApplicationFailure(subject: Self.path, reason: .refused) }
        held?.holds[id] = (target, [])
        do throws(ApplicationFailure) {
            try held?.sync(journal)
        } catch {
            if case .failure(let unreleased) = release(id) {
                throw ApplicationFailure(subject: "permitted front list", reason: .attempts([error, unreleased]))
            }
            throw error
        }
        return id
    }

    private func waitForTurn() async throws(ApplicationFailure) {
        let id = UUID()
        let (turns, turn) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        turn.onTermination = { [weak self] _ in
            _ = self?.waiters.withLock { waiters in waiters.removeValue(forKey: id) }
        }
        waiters.withLock { waiters in waiters[id] = turn }
        let woken: Void? = await turns.first { _ in true }
        if woken == nil {
            if !locking { wakeWaiters() }
            throw ApplicationFailure(subject: Self.path, reason: .cancelled)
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

    private func releaseOutcome(_ id: UUID) -> ApplicationFailure? {
        if case .failure(let unreleased) = release(id) { unreleased } else { nil }
    }

    func permit(_ process: pid_t) -> Result<Void, ApplicationFailure> {
        guard var permitting = held, let journal else { return .success(()) }
        permitting.holds = permitting.holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
        let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try permitting.sync(journal) }
        held = permitting
        return synced
    }

    private func startHeld() -> Held {
        let observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { [weak self] notification in
            let high = notification.userInfo?[kNSApplicationProcessSerialNumberHighKey] as? UInt32
            let low = notification.userInfo?[kNSApplicationProcessSerialNumberLowKey] as? UInt32
            guard let self, let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let high, let low else { return }
            let serial = ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low)
            Task { await self.recordLaunch(application: application, serial: serial) }
        }
        return Held(launches: observer)
    }

    private func recordLaunch(application: NSRunningApplication, serial: ProcessSerialNumber) {
        guard var joining = held, let journal, joining.permits(application), joining.listed[serial.number] == nil else { return }
        let outcome = Self.add([serial], to: journal)
        for added in outcome.added { joining.listed[added.number] = added }
        joining.joined = joining.joined.flatMap { _ in outcome.result }
        held = joining
    }

    private func release(_ hold: UUID) -> Result<Void, ApplicationFailure> {
        guard var releasing = held, let journal, releasing.holds.removeValue(forKey: hold) != nil else { return .success(()) }
        guard releasing.holds.isEmpty else {
            let synced: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try releasing.sync(journal) }
            held = releasing
            return synced
        }
        held = nil
        NSWorkspace.shared.notificationCenter.removeObserver(releasing.launches)
        let cleared: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in try Self.clear(journal) }
        let settled: Result<Void, ApplicationFailure> = settle()
        return releasing.joined.flatMap { _ in cleared }.flatMap { _ in settled }
    }

    private func settle() -> Result<Void, ApplicationFailure> {
        guard held == nil, let closing = exchange(&journal, with: nil) else { return .success(()) }
        return Result { () throws(ApplicationFailure) in
            do { try closing.close() } catch { throw ApplicationFailure(subject: Self.path, cause: error) }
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

    private static func add(_ serials: [ProcessSerialNumber], to journal: FileHandle) -> (added: [ProcessSerialNumber], result: Result<Void, ApplicationFailure>) {
        guard !serials.isEmpty else { return ([], .success(())) }
        do throws(ApplicationFailure) {
            try append(serials, to: journal)
        } catch {
            return ([], .failure(error))
        }
        var added: [ProcessSerialNumber] = []
        added.reserveCapacity(serials.count)
        for var serial in serials {
            let answer: CGError = unsafe SLPSAddToPermittedFrontPSNList(&serial)
            guard answer == .success else {
                return (added, .failure(ApplicationFailure(subject: "permitted front add of serial \(serial.number)", reason: .windowServer(answer))))
            }
            added.append(serial)
        }
        return (added, .success(()))
    }

    private static func remove(_ serials: [ProcessSerialNumber]) -> (kept: [ProcessSerialNumber], removed: Result<Void, ApplicationFailure>) {
        guard !serials.isEmpty else { return ([], .success(())) }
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
        guard !serials.isEmpty else { return }
        let stride: Int = MemoryLayout<ProcessSerialNumber>.stride
        let highOffset: Int = MemoryLayout<ProcessSerialNumber>.offset(of: \.highLongOfPSN) ?? 0
        let lowOffset: Int = MemoryLayout<ProcessSerialNumber>.offset(of: \.lowLongOfPSN) ?? MemoryLayout<UInt32>.size
        var journaled = Data(count: serials.count * stride)
        var bytes = journaled.mutableBytes
        for (index, serial) in serials.enumerated() {
            bytes.storeBytes(of: serial.highLongOfPSN, toByteOffset: index * stride + highOffset, as: UInt32.self)
            bytes.storeBytes(of: serial.lowLongOfPSN, toByteOffset: index * stride + lowOffset, as: UInt32.self)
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
        let highOffset: Int = MemoryLayout<ProcessSerialNumber>.offset(of: \.highLongOfPSN) ?? 0
        let lowOffset: Int = MemoryLayout<ProcessSerialNumber>.offset(of: \.lowLongOfPSN) ?? MemoryLayout<UInt32>.size
        let rawBytes = journaled.bytes
        let recorded: [ProcessSerialNumber] = (0..<journaled.count / stride).compactMap { index in
            guard let high = rawBytes.loadUnaligned(fromByteOffset: index * stride + highOffset, as: UInt32.self),
                let low = rawBytes.loadUnaligned(fromByteOffset: index * stride + lowOffset, as: UInt32.self)
            else { return nil }
            return ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low)
        }
        let serials: OrderedDictionary<UInt64, ProcessSerialNumber> = OrderedDictionary(recorded.reversed().map { serial in (serial.number, serial) }) { first, _ in first }
        let (last, unordered): (UInt64?, ApplicationFailure?) =
            switch frontSerial() {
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
