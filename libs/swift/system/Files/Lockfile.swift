internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
public import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Lockfile: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var stale: Duration = .seconds(10)
        public var update: Duration? = nil

        fileprivate var renewal: Duration { max(.milliseconds(1), min(update ?? stale / 2, stale / 2)) }

        fileprivate func rest(after age: Duration) -> Duration { age >= .zero && age < stale ? min(renewal, stale - age) : renewal }
    }

    public let path: FilePath
    public let policy: Policy

    public init(_ path: FilePath, policy: Policy = Policy()) { (self.path, self.policy) = (path, policy) }

    public static func withLocks<Value: Sendable, Failure: AggregateError & ClassifyingError>(
        _ lockfiles: [Self], within limit: Duration = .zero, clock: some Clock<Duration> = ContinuousClock(), wallClock: @escaping @Sendable () -> Date = { .now },
        _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let (outcome, released) = try await Failure.catching { try await holding(lockfiles, within: limit, clock: clock, wallClock: wallClock, body) }
        return try outcome.joined(with: released.map { failure in Failure(failure) })
    }

    @_disfavoredOverload public static func withLocks<Value: Sendable, Failure: Error>(
        _ lockfiles: [Self], within limit: Duration = .zero, clock: some Clock<Duration> = ContinuousClock(), wallClock: @escaping @Sendable () -> Date = { .now },
        _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(any Error) -> Value {
        let (outcome, released) = try await holding(lockfiles, within: limit, clock: clock, wallClock: wallClock, body)
        return try outcome.joined(with: released)
    }

    private static func holding<Value: Sendable, Failure: Error>(
        _ lockfiles: [Self], within limit: Duration, clock: some Clock<Duration>, wallClock: @escaping @Sendable () -> Date, _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(FileError) -> (outcome: Result<Value, Failure>, released: FileError?) {
        try FileError.checkCancellation()
        let ordered = lockfiles.uniqued(on: \.path).sorted { first, second in
            unsafe first.path.withPlatformString { lhs in unsafe second.path.withPlatformString { rhs in unsafe strcmp(lhs, rhs) < 0 } }
        }
        switch ordered.lazy.map(\.policy.renewal).min() {
        case nil: return (await Result(catching: body), nil)
        case let interval?:
            try FileError.require(limit <= .seconds(Int64.max), .system(.overflow, at: ordered[0].path))
            let (acquired, start) = try await acquire(ordered, until: clock.now.advanced(by: max(.zero, limit)), every: interval, clock: clock, wallClock: wallClock)
            let work = Deferred<Value, Failure>()
            let renewals = Task { await renew(acquired, from: start, every: interval, clock: clock) }
            _ = await Result { () async throws(FileError) in
                try await Task.race(
                    { () async throws(FileError) -> Void in
                        defer { renewals.cancel() }
                        try FileError.checkCancellation()
                        work.resolve(with: await Result(catching: body))
                    }, against: { await renewals.value.loss.map(Result.failure) })
            }
            let (held, loss) = await renewals.value
            let released = await release(held, within: interval, clock: clock)
            return (try FileError.require(work.result, or: (loss ?? .cancelled).adding([released])), FileError([loss, released]))
        }
    }

    fileprivate static func run<Value: Sendable, C: Clock>(
        until wake: C.Instant, clock: C, at path: FilePath, _ work: @escaping @Sendable () async throws(FileError) -> Value
    ) async throws(FileError) -> Value? {
        try await Task.race(
            { () async throws(FileError) -> Value? in try await work() },
            against: {
                do {
                    try await clock.sleep(until: wake, tolerance: nil)
                    return .success(nil)
                } catch is CancellationError where Task.isCancelled { return nil } catch { return .failure(FileError(classifying: error, at: path)) }
            })
    }

    // --- [ACQUISITION]

    private static func acquire<C: Clock<Duration>>(
        _ lockfiles: [Self], until ends: C.Instant, every interval: Duration, clock: C, wallClock: @Sendable () -> Date
    ) async throws(FileError) -> (locks: [Lock], start: C.Instant) {
        try FileError.checkCancellation()
        let start = clock.now
        let wall = try FileError.catching(at: lockfiles[0].path) { try wallClock().unixDuration }
        var held: [Lock] = []
        let refused = lockfiles.firstNonNil { file -> (Lockfile, FileError)? in
            do throws(FileError) {
                try FileError.checkCancellation()
                held.append(try Lock.acquire(file, at: wall))
                return nil
            } catch { return (file, error) }
        }
        switch refused {
        case nil: return (held, start)
        case (let file, let failure)?:
            let released = await release(held, within: interval, clock: clock)
            try FileError.require(released == nil && failure.is(\.alreadyLocked) && start < ends, failure.adding([released]))
            try await file.waitForRelease(from: start, until: ends, clock: clock, at: wall)
            return try await acquire(lockfiles, until: ends, every: interval, clock: clock, wallClock: wallClock)
        }
    }

    private func waitForRelease<C: Clock<Duration>>(from start: C.Instant, until ends: C.Instant, clock: C, at wall: Duration) async throws(FileError) {
        let watch = try FileError.ifPresent(path.url) {
            let owner = OwnedFileDescriptor(try Lock.open(path))
            let held = try owner.descriptor.stat().revision
            return (held: held, events: owner.watch([.deleted, .renamed, .attributes, .unlocked]))
        }
        switch watch {
        case nil: ()
        case (let held, let events)?:
            defer { await events.end() }
            let wake = min(ends, start.advanced(by: policy.rest(after: wall - held.modified)))
            _ = try await Self.run(until: wake, clock: clock, at: path) { [path] () async throws(FileError) in
                await events.changes.first { change in !change.isEmpty || Result { () throws(Errno) in try path.status(followingLinks: false)?.revision } != .success(held) }
            }
        }
    }

    // --- [OWNERSHIP]

    private static func renew<C: Clock<Duration>>(_ locks: [Lock], from start: C.Instant, every interval: Duration, clock: C) async -> (locks: [Lock], loss: FileError?) {
        var (held, due) = (locks, start.advanced(by: interval))
        do throws(FileError) {
            while try await isDue(at: due, clock: clock, path: locks[0].path) {
                try await held.indices.async.forEach { index async throws(FileError) in try await held[index].renew(within: interval, clock: clock) }
                due = clock.now.advanced(by: interval)
            }
            return (held, nil)
        } catch { return (held, error) }
    }

    private static func isDue<C: Clock>(at due: C.Instant, clock: C, path: FilePath) async throws(FileError) -> Bool {
        let cancelled: Void? = try await run(until: due, clock: clock, at: path) { () async throws(FileError) in _ = await Result(catching: Task.waitForCancellation) }
        return cancelled == nil
    }

    private static func release(_ locks: [Lock], within interval: Duration, clock: some Clock<Duration>) async -> FileError? {
        let failures: [FileError?] = await withTaskCancellationShield {
            await locks.reversed().async.reduce(into: []) { failures, lock in failures.append(await lock.released(within: interval, clock: clock)) }
        }
        return FileError(failures)
    }
}

private struct Lock: Sendable {
    let path: FilePath
    let descriptor: FileDescriptor
    var revision: Stat.Revision

    static func acquire(_ lockfile: Lockfile, at wall: Duration) throws(FileError) -> Self {
        do throws(FileError) { return try create(lockfile.path) } catch .alreadyLocked {
            try reclaim(lockfile.path, before: wall - lockfile.policy.stale)
            return try create(lockfile.path)
        }
    }

    static func open(_ path: FilePath, options: FileDescriptor.OpenOptions = []) throws(Errno) -> FileDescriptor {
        try FileDescriptor.open(path, relativeTo: .workingDirectory, .readOnly, options: options.union([.directory, .noFollow, .closeOnExec]))
    }

    private static func create(_ path: FilePath) throws(FileError) -> Self {
        do throws(Errno) { try path.makeDirectory(permissions: .ownerReadWriteExecute) } catch { throw error == .fileExists ? .alreadyLocked(path) : .system(error, at: path) }
        return try FileError.catching(at: path) {
            let owner = OwnedFileDescriptor(try open(path))
            let revision = try owner.descriptor.stat().revision
            try FileError.require(try path.status(followingLinks: false)?.revision == revision, .lockLost(path))
            return Self(path: path, descriptor: owner.relinquish(), revision: revision)
        }
    }

    private static func reclaim(_ path: FilePath, before expiration: Duration) throws(FileError) {
        do throws(Errno) {
            let owner = OwnedFileDescriptor(try open(path, options: [.exclusiveLock, .nonBlocking]))
            let held = try owner.descriptor.stat().revision
            let named = try path.status(followingLinks: false)?.revision
            try Errno.require(held.modified < expiration && named == held, .wouldBlock)
            try path.removeDirectory()
            try owner.close()
        } catch where error == .noSuchFileOrDirectory {} catch { throw error == .wouldBlock ? .alreadyLocked(path) : .system(error, at: path) }
    }

    mutating func renew(within interval: Duration, clock: some Clock<Duration>) async throws(FileError) {
        revision = try await holding(within: interval, clock: clock) { [descriptor] () throws(Errno) in
            _ = try fileCall { futimens(descriptor.rawValue, nil) }
            return try descriptor.stat().revision
        }
    }

    func released(within interval: Duration, clock: some Clock<Duration>) async -> FileError? {
        let owner = OwnedFileDescriptor(descriptor)
        defer { extendLifetime(owner) }
        return await FileError.failure { () async throws(FileError) in try await holding(within: interval, clock: clock, path.removeDirectory) }
    }

    private func holding<Value: Sendable>(within interval: Duration, clock: some Clock<Duration>, _ operation: () throws(Errno) -> Value) async throws(FileError) -> Value {
        try await withTaskCancellationShield { () async throws(FileError) in
            let reserved: Void? = try await Lockfile.run(until: clock.now.advanced(by: interval), clock: clock, at: path) { [path, descriptor] () async throws(FileError) in
                do throws(Errno) { try await descriptor.lock(.exclusive) } catch { throw FileError.system(error, at: path) }
            }
            return try FileError.catching(at: path) {
                try Errno.require(try reserved != nil || descriptor.tryLock(.exclusive), .wouldBlock)
                try FileError.require(try path.status(followingLinks: false)?.revision == revision, .lockLost(path))
                let value = try operation()
                try descriptor.unlock()
                return value
            }
        }
    }
}
