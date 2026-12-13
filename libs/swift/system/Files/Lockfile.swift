internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import Encoding
public import Foundation
public import System

// --- [MODELS] --------------------------------------------------------------------------

private enum AcquireOutcome {
    case acquired([Lock])
    case blocked(held: [Lock], target: Lockfile, failure: FileError)

    consuming func acquiring(_ next: Lockfile, at now: Date) -> Self {
        switch consume self {
        case .blocked(let held, let target, let failure): return .blocked(held: held, target: target, failure: failure)
        case .acquired(var held):
            do throws(FileError) {
                held.append(try Lock.acquire(next, now: now))
                return .acquired(held)
            } catch { return .blocked(held: held, target: next, failure: error) }
        }
    }
}

private enum RaceOutcome<Value: Sendable, Failure: Error>: Sendable {
    case body(Result<Value, Failure>)
    case lost(FileError)
}

public struct Lockfile: Sendable {
    public struct Policy: Equatable, Sendable {
        public var stale: Duration
        public var update: Duration

        public init(stale: Duration = .seconds(10), update: Duration? = nil) {
            self.stale = stale
            self.update = update ?? stale / 2
        }
    }

    public let url: URL
    public let policy: Policy
    public var stale: Duration { policy.stale }
    public var update: Duration { policy.update }

    public init(_ url: URL, policy: Policy) {
        self.url = url
        self.policy = policy
    }

    public init(_ url: URL, stale: Duration = .seconds(10), update: Duration? = nil) { self.init(url, policy: Policy(stale: stale, update: update)) }

    public static func withLocks<Value: Sendable, Failure: Error>(
        _ lockfiles: [Self], within deadline: Duration = .zero, clock: some Clock<Duration> & Sendable = ContinuousClock(), wallClock: @escaping @Sendable () -> Date = { .now },
        releaseEvents: @escaping @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?> = { descriptor throws(Errno) in
            try FileEvent.events(of: descriptor, eventMask: [.delete, .rename, .attrib])
        }, _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(AggregateError<FileError>) -> (outcome: Result<Value, Failure>, released: AggregateError<FileError>?) {
        let paths = lockfiles.compactMap { lock in FilePath(lock.url) }
        let validation: Result<Void, AggregateError<FileError>> =
            switch lockfiles.first(where: { lock in lock.update <= .zero || lock.update >= lock.stale || FilePath(lock.url) == nil }) {
            case let invalid?: .failure(AggregateError(first: .init(.invalidPath(invalid.url))))
            case nil where paths.count != Set(paths).count: .failure(AggregateError(first: .init(.system(.invalidArgument, at: nil))))
            case nil: .success(())
            }
        try validation.get()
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
    ) async throws(AggregateError<FileError>) -> Holder {
        let cancelled = AggregateError(first: FileError(.cancelled))
        let attempts = AsyncStream(unfolding: {
            await Result { () async throws(AggregateError<FileError>) -> Holder? in
                do { try Task.checkCancellation() } catch { throw cancelled }
                let now = wallClock()
                switch lockfiles.reduce(AcquireOutcome.acquired([]), { previous, next in previous.acquiring(next, at: now) }) {
                case .acquired(let locks): return Holder(locks)
                case .blocked(let held, let target, let failure):
                    switch (release(held), failure.reason) {
                    case (let released?, _): throw AggregateError(first: failure, remaining: released.errors)
                    case (nil, .alreadyLocked) where clock.now < ends:
                        do throws(FileError) {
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
    ) async throws(FileError) {
        let opened = try Lock.open(at: url)
        switch consume opened {
        case nil: ()
        case let watched?:
            try await watched.closing(url) { descriptor async throws(FileError) in
                let held = try FileError.catching(as: FileError.system(url.filePath)) { () throws(Errno) in try descriptor.stat() }
                let remaining = Duration(held.st_mtim) + stale - .seconds(wallClock().timeIntervalSince1970)
                switch remaining {
                case ...Duration.zero: ()
                default:
                    let wake = min(ends, clock.now.advanced(by: remaining))
                    let events = try FileError.catching(as: FileError.system(url.filePath)) { () throws(Errno) in try releaseEvents(descriptor) }
                    try await Task.race { () async throws(FileError) in
                        let change = await events.map { event in
                            Result { () throws(FileError) in
                                switch event {
                                case .some: true
                                case nil: try Lock.read(url).map { current in current.inode != held.inode || current.deviceID != held.deviceID } ?? true
                                }
                            }
                        }.first { outcome in outcome[case: \.success] != false }
                        _ = try (change ?? .failure(.init(.cancelled))).get()
                    } against: { () async throws(FileError) in
                        try await FileError.catching { try await clock.sleep(until: wake, tolerance: nil) }
                    }
                }
            }
        }
    }

    fileprivate static func release(_ locks: [Lock]) -> AggregateError<FileError>? {
        let failures: [FileError] = locks.reversed().compactMap { lock in
            do throws(FileError) {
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

    static func acquire(_ lockfile: Lockfile, now: Date) throws(FileError) -> Self {
        let url = lockfile.url
        do throws(FileError) { return try create(url) } catch  where error.reason.is(\.alreadyLocked) {
            try reclaim(url, olderThan: .seconds(now.timeIntervalSince1970) - lockfile.stale)
            return try create(url)
        }
    }

    static func open(at url: URL, options: FileDescriptor.OpenOptions = []) throws(FileError) -> OwnedFileDescriptor? {
        let descriptor: FileDescriptor? = try FileError.ifPresent(url) { try FileDescriptor.open(url.filePath, .readOnly, options: options.union([.directory, .noFollow, .closeOnExec])) }
        return descriptor.map(OwnedFileDescriptor.init)
    }

    static func read(_ url: URL) throws(FileError) -> Stat? {
        try FileError.ifPresent(url) { try url.filePath.stat(followTargetSymlink: false) }.map { (stat: Stat) throws(FileError) -> Stat in
            switch stat.type {
            case .directory: stat
            default: throw .init(.lockLost(url))
            }
        }
    }

    private static func reclaim(_ url: URL, olderThan expiration: Duration) throws(FileError) {
        let opened: OwnedFileDescriptor?
        do throws(FileError) { opened = try open(at: url, options: [.exclusiveLock, .nonBlocking]) } catch  where error.reason[case: \.system]?.0 == .wouldBlock { throw .init(.alreadyLocked(url)) }
        switch consume opened {
        case nil: ()
        case let owner?:
            try owner.closing(url) { descriptor throws(FileError) in
                let observed = try FileError.catching(as: FileError.system(url.filePath)) { () throws(Errno) in try descriptor.stat() }
                switch try read(url) {
                case nil: ()
                case let current? where current.inode == observed.inode && current.deviceID == observed.deviceID && Duration(current.st_mtim) < expiration: try remove(url)
                default: throw .init(.alreadyLocked(url))
                }
            }
        }
    }

    func update() throws(FileError) -> Self {
        try coordinating { () throws(FileError) in
            switch futimens(descriptor.rawValue, nil) {
            case 0:
                switch try Self.read(url) {
                case let current? where current.inode == inode && current.deviceID == device:
                    return Self(url: url, descriptor: descriptor, inode: inode, device: device, modified: Duration(current.st_mtim))
                default: throw .init(.lockLost(url))
                }
            default:
                let error = Errno(rawValue: errno)
                throw .init(error == .noSuchFileOrDirectory ? .lockLost(url) : .system(error, at: url.filePath))
            }
        }
    }

    func release() throws(FileError) { try OwnedFileDescriptor(descriptor).closing(url) { _ throws(FileError) in try coordinating { () throws(FileError) in try Self.remove(url) } } }

    private func coordinating<Value>(_ operation: () throws(FileError) -> Value) throws(FileError) -> Value {
        let opened = try Self.open(at: url, options: .exclusiveLock)
        switch consume opened {
        case nil: throw .init(.lockLost(url))
        case let owner?:
            return try owner.closing(url) { locked throws(FileError) in
                let holding = try FileError.catching(as: FileError.system(url.filePath)) { () throws(Errno) in try locked.stat() }
                return switch try Self.read(url) {
                case let current? where holding.inode == inode && holding.deviceID == device && current.inode == inode && current.deviceID == device && Duration(current.st_mtim) == modified:
                    try operation()
                default: throw .init(.lockLost(url))
                }
            }
        }
    }

    private static func create(_ url: URL) throws(FileError) -> Self {
        let location =
            switch FilePath(url) {
            case let path? where path.lastComponent?.kind == .regular: path
            default: throw FileError(.invalidPath(url))
            }
        let temporary = location.removingLastComponent().appending(".\(UUID().uuidString).lock")
        let stage = temporary.url
        _ = try FileError.catching(as: FileError.system(temporary)) { () throws(Errno) in
            try fileCall { unsafe temporary.withPlatformString { path in unsafe mkdir(path, FilePermissions.ownerReadWriteExecute.rawValue) } }
        }
        do throws(FileError) {
            let opened = try open(at: stage)
            switch consume opened {
            case nil: throw .init(.lockLost(stage))
            case let owner?:
                let stated = try FileError.catching(as: FileError.system(temporary)) { () throws(Errno) in try owner.descriptor.stat() }
                do throws(Errno) { try temporary.rename(to: location, options: .exclusive) } catch { throw .init(error == .fileExists ? .alreadyLocked(url) : .system(error, at: location)) }
                return Self(url: url, descriptor: owner.intoRaw(), inode: stated.inode, device: stated.deviceID, modified: Duration(stated.st_mtim))
            }
        } catch {
            let primary = error
            do throws(FileError) { try remove(stage) } catch { throw .combined(primary, error) }
            throw primary
        }
    }

    private static func remove(_ url: URL) throws(FileError) { _ = try FileError.ifPresent(url) { try fileCall { unsafe url.filePath.withPlatformString { path in unsafe rmdir(path) } } } }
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

    func heartbeat(every interval: Duration, clock: some Clock<Duration> & Sendable) async -> FileError? {
        await AsyncTimerSequence(interval: interval, clock: clock).compactMap { _ in await self.renew() }.first { _ in true }
    }

    private func renew() -> FileError? {
        locks.indices.lazy.compactMap { [self] index in
            do throws(FileError) {
                locks[index] = try locks[index].update()
                return nil
            } catch { return error }
        }.first
    }
}
