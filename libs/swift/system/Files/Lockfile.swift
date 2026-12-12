internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import Encoding
public import Foundation
public import System

// --- [MODELS] --------------------------------------------------------------------------

private enum AcquireOutcome {
    case acquired([Lock])
    case blocked(held: [Lock], target: Lockfile, failure: DomainError<FileReason>)

    consuming func acquiring(_ next: Lockfile, at now: Date) -> Self {
        switch consume self {
        case .blocked(let held, let target, let failure): return .blocked(held: held, target: target, failure: failure)
        case .acquired(var held):
            do throws(DomainError<FileReason>) {
                held.append(try Lock.acquire(next, now: now))
                return .acquired(held)
            } catch { return .blocked(held: held, target: next, failure: error) }
        }
    }
}

private enum RaceOutcome<Value: Sendable, Failure: Error>: Sendable {
    case body(Result<Value, Failure>)
    case lost(DomainError<FileReason>)
}

public struct Lockfile: Sendable {
    public let url: URL
    public let stale: Duration
    public let update: Duration

    public init(_ url: URL, stale: Duration = .seconds(10), update: Duration? = nil) {
        self.url = url
        self.stale = stale
        self.update = update ?? stale / 2
    }

    public static func withLocks<Value: Sendable, Failure: Error>(
        _ lockfiles: [Self], within deadline: Duration = .zero, clock: some Clock<Duration> & Sendable = ContinuousClock(), wallClock: @escaping @Sendable () -> Date = { .now },
        releaseEvents: @escaping @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?> = { descriptor throws(Errno) in
            try FileEvent.events(of: descriptor, eventMask: [.delete, .rename, .attrib])
        }, _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(AggregateError<DomainError<FileReason>>) -> (outcome: Result<Value, Failure>, released: AggregateError<DomainError<FileReason>>?) {
        let paths = lockfiles.compactMap { lock in FilePath(lock.url) }
        switch lockfiles.first(where: { lock in lock.update <= .zero || lock.update >= lock.stale || FilePath(lock.url) == nil }) {
        case let invalid?: throw AggregateError(first: .init(file: invalid.url, reason: .system(.invalidArgument)))
        case nil: break
        }
        switch paths.count - Set(paths).count {
        case 0: break
        default: throw AggregateError(first: .init(subject: String(describing: Self.self), reason: .system(.invalidArgument)))
        }
        let ordered = lockfiles.sorted { first, second in first.url.filePath.string < second.url.filePath.string }
        let holder = try await acquire(ordered, until: clock.now.advanced(by: deadline), clock: clock, wallClock: wallClock, releaseEvents: releaseEvents)
        let outcome: RaceOutcome<Value, Failure> =
            switch ordered.map(\.update).min() {
            case let interval?:
                await Task.race { () async -> RaceOutcome<Value, Failure> in
                    .body(await Result { () async throws(Failure) -> Value in try await body() })
                } until: { () async -> Result<RaceOutcome<Value, Failure>, Never>? in
                    await holder.heartbeat(every: interval, clock: clock).map { error in .success(.lost(error)) }
                }
            case nil: .body(await Result { () async throws(Failure) -> Value in try await body() })
            }
        let released = release(await holder.takeLocks())
        return switch outcome {
        case .body(let result): (outcome: result, released: released)
        case .lost(let error): throw AggregateError(first: error, remaining: released?.errors ?? [])
        }
    }

    private static func acquire<C: Clock<Duration> & Sendable>(
        _ lockfiles: [Self], until ends: C.Instant, clock: C, wallClock: @escaping @Sendable () -> Date, releaseEvents: @escaping @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>
    ) async throws(AggregateError<DomainError<FileReason>>) -> Holder {
        let cancelled = AggregateError(first: DomainError<FileReason>(subject: String(describing: Self.self), reason: .cancelled))
        let attempts = AsyncStream(unfolding: {
            await Result { () async throws(AggregateError<DomainError<FileReason>>) -> Holder? in
                do { try Task.checkCancellation() } catch { throw cancelled }
                let now = wallClock()
                switch lockfiles.reduce(AcquireOutcome.acquired([]), { previous, next in previous.acquiring(next, at: now) }) {
                case .acquired(let locks): return Holder(locks)
                case .blocked(let held, let target, let failure):
                    switch (release(held), failure.reason) {
                    case let (released?, _): throw AggregateError(first: failure, remaining: released.errors)
                    case (nil, .alreadyLocked) where clock.now < ends:
                        do throws(DomainError<FileReason>) {
                            try await target.waitForRelease(until: ends, clock: clock, wallClock: wallClock, releaseEvents: releaseEvents)
                            return nil
                        } catch { throw AggregateError(first: error) }
                    case (nil, _): throw AggregateError(first: failure)
                    }
                }
            }
        })
        let terminal = await attempts.first { attempt in
            switch attempt {
            case .success(nil): false
            case .success(.some), .failure: true
            }
        }
        return switch try terminal?.get() {
        case let holder?: holder
        case nil: throw cancelled
        }
    }

    private func waitForRelease<C: Clock<Duration> & Sendable>(
        until ends: C.Instant, clock: C, wallClock: @Sendable () -> Date, releaseEvents: @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>
    ) async throws(DomainError<FileReason>) {
        let opened = try Lock.open(at: url)
        switch consume opened {
        case nil: break
        case let watched?:
            try await watched.closing(
                { descriptor async throws(DomainError<FileReason>) in
                    let held = try DomainError<FileReason>.catching(subject: url.filePath.string) { try descriptor.stat() }
                    let remaining = Duration(held.st_mtim) + stale - .seconds(wallClock().timeIntervalSince1970)
                    switch remaining {
                    case ...Duration.zero: break
                    default:
                        let wake = min(ends, clock.now.advanced(by: remaining))
                        let events = try DomainError<FileReason>.catching(subject: url.filePath.string) { try releaseEvents(descriptor) }
                        try await Task.race { () async throws(DomainError<FileReason>) in
                            let change = await events.map { event in
                                Result { () throws(DomainError<FileReason>) in
                                    switch event {
                                    case .some: true
                                    case nil: try Lock.read(url).map { current in current.inode != held.inode || current.deviceID != held.deviceID } ?? true
                                    }
                                }
                            }.first { outcome in outcome != .success(false) }
                            _ = try (change ?? .failure(.init(file: url, reason: .cancelled))).get()
                        } against: { () async throws(DomainError<FileReason>) in
                            try await DomainError<FileReason>.catching(subject: url.filePath.string) { try await clock.sleep(until: wake, tolerance: nil) }
                        }
                    }
                }, mapClose: { error in DomainError<FileReason>(file: url, error) },
                combine: { primary, closing in DomainError<FileReason>(file: url, AggregateError(first: primary, remaining: [closing])) })
        }
    }

    fileprivate static func release(_ locks: [Lock]) -> AggregateError<DomainError<FileReason>>? {
        let failures: [DomainError<FileReason>] = locks.reversed().compactMap { lock in
            do throws(DomainError<FileReason>) {
                try lock.release()
                return nil
            } catch { return error }
        }
        return AggregateError(failures)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct Lock: Sendable {
    let url: URL
    let descriptor: FileDescriptor
    let inode: Inode
    let device: DeviceID
    let modified: Duration

    static func acquire(_ lockfile: Lockfile, now: Date) throws(DomainError<FileReason>) -> Self {
        let url = lockfile.url
        do throws(DomainError<FileReason>) { return try create(url) } catch let conflict where conflict.reason == .alreadyLocked {
            try reclaim(url, olderThan: .seconds(now.timeIntervalSince1970) - lockfile.stale)
            return try create(url)
        }
    }

    static func open(at url: URL, options: FileDescriptor.OpenOptions = []) throws(DomainError<FileReason>) -> OwnedFileDescriptor? {
        let descriptor: FileDescriptor? = try DomainError<FileReason>.ifPresent(url) { try FileDescriptor.open(url.filePath, .readOnly, options: options.union([.directory, .noFollow, .closeOnExec])) }
        return descriptor.map(OwnedFileDescriptor.init)
    }

    static func read(_ url: URL) throws(DomainError<FileReason>) -> Stat? {
        try DomainError<FileReason>.ifPresent(url) { try url.filePath.stat(followTargetSymlink: false) }.map { (stat: Stat) throws(DomainError<FileReason>) -> Stat in
            switch stat.type {
            case .directory: stat
            default: throw .init(file: url, reason: .lockLost)
            }
        }
    }

    private static func reclaim(_ url: URL, olderThan expiration: Duration) throws(DomainError<FileReason>) {
        let opened: OwnedFileDescriptor?
        do throws(DomainError<FileReason>) { opened = try open(at: url, options: [.exclusiveLock, .nonBlocking]) } catch  where error.reason == .system(.wouldBlock) {
            throw .init(file: url, reason: .alreadyLocked)
        }
        switch consume opened {
        case nil: break
        case let owner?:
            try closing(owner, at: url) { descriptor throws(DomainError<FileReason>) in
                let observed = try DomainError<FileReason>.catching(subject: url.filePath.string) { try descriptor.stat() }
                switch try read(url) {
                case nil: break
                case let current? where current.inode == observed.inode && current.deviceID == observed.deviceID && Duration(current.st_mtim) < expiration: try remove(url)
                default: throw .init(file: url, reason: .alreadyLocked)
                }
            }
        }
    }

    func update() throws(DomainError<FileReason>) -> Self {
        try coordinating { () throws(DomainError<FileReason>) in
            switch futimens(descriptor.rawValue, nil) {
            case 0:
                switch try Self.read(url) {
                case let current? where current.inode == inode && current.deviceID == device:
                    return Self(url: url, descriptor: descriptor, inode: inode, device: device, modified: Duration(current.st_mtim))
                default: throw .init(file: url, reason: .lockLost)
                }
            default:
                let error = Errno(rawValue: errno)
                throw .init(file: url, reason: error == .noSuchFileOrDirectory ? .lockLost : .system(error))
            }
        }
    }

    func release() throws(DomainError<FileReason>) {
        try Self.closing(OwnedFileDescriptor(descriptor), at: url) { _ throws(DomainError<FileReason>) in try coordinating { () throws(DomainError<FileReason>) in try Self.remove(url) } }
    }

    private func coordinating<Value>(_ operation: () throws(DomainError<FileReason>) -> Value) throws(DomainError<FileReason>) -> Value {
        let opened = try Self.open(at: url, options: .exclusiveLock)
        switch consume opened {
        case nil: throw .init(file: url, reason: .lockLost)
        case let owner?:
            return try Self.closing(owner, at: url) { locked throws(DomainError<FileReason>) in
                let holding = try DomainError<FileReason>.catching(subject: url.filePath.string) { try locked.stat() }
                return switch try Self.read(url) {
                case let current? where holding.inode == inode && holding.deviceID == device && current.inode == inode && current.deviceID == device && Duration(current.st_mtim) == modified:
                    try operation()
                default: throw .init(file: url, reason: .lockLost)
                }
            }
        }
    }

    private static func closing<Value>(
        _ owner: consuming OwnedFileDescriptor, at url: URL, _ operation: (FileDescriptor) throws(DomainError<FileReason>) -> Value
    ) throws(DomainError<FileReason>) -> Value {
        try owner.closing(
            operation, mapClose: { failure in DomainError<FileReason>(file: url, failure) },
            combine: { primary, cleanup in DomainError<FileReason>(file: url, AggregateError(first: primary, remaining: [cleanup])) })
    }

    private static func create(_ url: URL) throws(DomainError<FileReason>) -> Self {
        let location = try DomainError<FileReason>.catching(subject: url.path(percentEncoded: false)) {
            switch FilePath(url) {
            case let path? where path.lastComponent?.kind == .regular: path
            default: throw Errno.invalidArgument
            }
        }
        let temporary = location.removingLastComponent().appending(".\(UUID().uuidString).lock")
        let stage = temporary.url
        _ = try DomainError<FileReason>.catching(subject: temporary.string) {
            try fileCall { unsafe temporary.withPlatformString { path in unsafe mkdir(path, FilePermissions.ownerReadWriteExecute.rawValue) } }
        }
        do throws(DomainError<FileReason>) {
            let opened = try open(at: stage)
            switch consume opened {
            case nil: throw .init(file: stage, reason: .lockLost)
            case let owner?:
                let stated = try DomainError<FileReason>.catching(subject: temporary.string) { try owner.descriptor.stat() }
                do throws(Errno) { try temporary.rename(to: location, options: .exclusive) } catch { throw .init(file: url, reason: error == .fileExists ? .alreadyLocked : .system(error)) }
                return Self(url: url, descriptor: owner.intoRaw(), inode: stated.inode, device: stated.deviceID, modified: Duration(stated.st_mtim))
            }
        } catch {
            let primary = error
            do throws(DomainError<FileReason>) { try remove(stage) } catch { throw .init(file: url, AggregateError(first: primary, remaining: [error])) }
            throw primary
        }
    }

    private static func remove(_ url: URL) throws(DomainError<FileReason>) {
        _ = try DomainError<FileReason>.ifPresent(url) { try fileCall { unsafe url.filePath.withPlatformString { path in unsafe rmdir(path) } } }
    }
}

private actor Holder {
    // --- [STATE]

    private var locks: [Lock]

    init(_ locks: [Lock]) { self.locks = locks }

    deinit { _ = Lockfile.release(locks) }

    func takeLocks() -> [Lock] {
        let acquired = locks
        locks = []
        return acquired
    }

    // --- [HEARTBEAT]

    func heartbeat(every interval: Duration, clock: some Clock<Duration> & Sendable) async -> DomainError<FileReason>? {
        await AsyncTimerSequence(interval: interval, clock: clock).compactMap { _ in await self.renew() }.first { _ in true }
    }

    private func renew() -> DomainError<FileReason>? {
        locks.indices.lazy.compactMap { [self] index in
            do throws(DomainError<FileReason>) {
                locks[index] = try locks[index].update()
                return nil
            } catch { return error }
        }.first
    }
}
