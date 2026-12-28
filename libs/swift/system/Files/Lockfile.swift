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
    }

    private struct Refusal: Error {
        let lockfile: Lockfile
        let failure: FileError
        let held: [Lock]
    }

    public let path: FilePath
    public let policy: Policy

    public init(_ path: FilePath, policy: Policy = Policy()) { (self.path, self.policy) = (path, policy) }

    public static func withLocks<Value: Sendable, Failure: AggregateError & ClassifyingError>(
        _ lockfiles: [Self], within limit: Duration = .zero, clock: some Clock<Duration> = ContinuousClock(), wallClock: @escaping @Sendable () -> Date = { .now },
        _ body: @escaping @Sendable () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let (outcome, released) = try await Failure.catching { try await holding(lockfiles, within: limit, clock: clock, wallClock: wallClock, body) }
        return try outcome.joined(with: released)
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
        let byPath = [String: Self](lockfiles.lazy.map { lockfile in (lockfile.path.string, lockfile) }) { first, _ in first }
        let ordered = byPath.sorted { first, second in first.key < second.key }.map(\.value)
        let holder = try await acquire(ordered, until: clock.now.advanced(by: limit), clock: clock, wallClock: wallClock)
        let renewals = Task { await holder.heartbeat(every: ordered.lazy.map(\.policy.renewal).min(), clock: clock) }
        let outcome = await Result { () async throws(FileError) in
            try await Task.race(
                { () async throws(FileError) in
                    defer { renewals.cancel() }
                    return await Result(catching: body)
                }, against: { await renewals.value.map(Result.failure) })
        }
        let released = release(await holder.takeLocks())
        return switch outcome {
        case .success(let finished): (finished, released)
        case .failure(let lost): throw lost.adding([released])
        }
    }

    private static func acquire<C: Clock<Duration>>(_ lockfiles: [Self], until ends: C.Instant, clock: C, wallClock: @Sendable () -> Date) async throws(FileError) -> Holder {
        try FileError.checkCancellation()
        let now = wallClock()
        let taken = lockfiles.reduce(Result<[Lock], Refusal>.success([])) { taken, next in
            taken.flatMap { held in Result { () throws(FileError) in held + [try Lock.acquire(next, at: now)] }.mapError { failure in Refusal(lockfile: next, failure: failure, held: held) } }
        }
        switch taken {
        case .success(let locks): return Holder(locks)
        case .failure(let refusal):
            let released = release(refusal.held)
            switch released {
            case nil where refusal.failure.is(\.alreadyLocked) && clock.now < ends:
                try await refusal.lockfile.waitForRelease(until: ends, clock: clock, at: now)
                return try await acquire(lockfiles, until: ends, clock: clock, wallClock: wallClock)
            case .some, nil: throw refusal.failure.adding([released])
            }
        }
    }

    private func waitForRelease<C: Clock<Duration>>(until ends: C.Instant, clock: C, at now: Date) async throws(FileError) {
        let watch = try FileError.ifPresent(path.url) {
            let owner = OwnedFileDescriptor(try Lock.open(path))
            return (held: try owner.descriptor.stat(), changes: try owner.descriptor.changes([.deleted, .renamed, .attributes]))
        }
        switch watch {
        case nil: ()
        case (let held, let changes)?:
            let remaining = Duration(held.st_mtim) + policy.stale - .seconds(now.timeIntervalSince1970)
            let rest = remaining > .zero ? min(remaining, policy.renewal) : policy.renewal
            _ = await Task.withDeadline(in: min(rest, clock.now.duration(to: ends)), clock: clock) { [path] in
                await changes.first { change in !change.isEmpty || Result { () throws(Errno) in try path.stat(followTargetSymlink: false).identity } != .success(held.identity) }
            }
        }
    }

    fileprivate static func release(_ locks: [Lock]) -> FileError? {
        FileError(
            locks.reversed().compactMap { lock -> FileError? in
                switch Result(catching: lock.release) {
                case .success: nil
                case .failure(let error): error
                }
            })
    }
}

private struct Lock: Sendable {
    let path: FilePath
    let descriptor: FileDescriptor
    let identity: Stat.Identity
    let modified: Duration

    static func acquire(_ lockfile: Lockfile, at now: Date) throws(FileError) -> Self {
        do throws(FileError) { return try create(lockfile.path) } catch .alreadyLocked {
            try reclaim(lockfile.path, before: .seconds(now.timeIntervalSince1970) - lockfile.policy.stale)
            return try create(lockfile.path)
        }
    }

    static func open(_ path: FilePath, options: FileDescriptor.OpenOptions = []) throws(Errno) -> FileDescriptor {
        try FileDescriptor.open(path, relativeTo: .workingDirectory, .readOnly, options: options.union([.directory, .noFollow, .closeOnExec]))
    }

    private static func create(_ path: FilePath) throws(FileError) -> Self {
        do throws(Errno) { _ = try fileCall { unsafe path.withPlatformString { name in unsafe mkdir(name, FilePermissions.ownerReadWriteExecute.rawValue) } } } catch {
            throw error == .fileExists ? .alreadyLocked(path) : .system(error, at: path)
        }
        do throws(Errno) {
            let owner = OwnedFileDescriptor(try open(path))
            let stat = try owner.descriptor.stat()
            return Self(path: path, descriptor: owner.relinquish(), identity: stat.identity, modified: Duration(stat.st_mtim))
        } catch {
            _ = Result { () throws(Errno) in try path.removeDirectory() }
            throw FileError.system(error, at: path)
        }
    }

    private static func reclaim(_ path: FilePath, before expiration: Duration) throws(FileError) {
        do throws(Errno) {
            let owner = OwnedFileDescriptor(try open(path, options: [.exclusiveLock, .nonBlocking]))
            let (held, named) = (try owner.descriptor.stat(), try path.stat(followTargetSymlink: false))
            switch Duration(named.st_mtim) {
            case ..<expiration where named.identity == held.identity: try path.removeDirectory()
            default: throw .wouldBlock
            }
            try owner.close()
        } catch where error == .noSuchFileOrDirectory {} catch { throw error == .wouldBlock ? .alreadyLocked(path) : .system(error, at: path) }
    }

    func updated() throws(FileError) -> Self {
        try holding { () throws(Errno) in
            _ = try fileCall { futimens(descriptor.rawValue, nil) }
            return Self(path: path, descriptor: descriptor, identity: identity, modified: Duration(try descriptor.stat().st_mtim))
        }
    }

    func release() throws(FileError) {
        let owner = OwnedFileDescriptor(descriptor)
        try holding(path.removeDirectory)
        do throws(Errno) { try owner.close() } catch { throw FileError.system(error, at: path) }
    }

    private func holding<Value>(_ operation: () throws(Errno) -> Value) throws(FileError) -> Value {
        do throws(Errno) {
            let owner = OwnedFileDescriptor(try Self.open(path, options: .exclusiveLock))
            let (held, named) = (try owner.descriptor.stat(), try path.stat(followTargetSymlink: false))
            switch (held.identity, named.identity, Duration(named.st_mtim)) {
            case (identity, identity, modified):
                let value = try operation()
                try owner.close()
                return value
            default: throw .noSuchFileOrDirectory
            }
        } catch { throw error == .noSuchFileOrDirectory ? .lockLost(path) : .system(error, at: path) }
    }
}

private actor Holder {
    private var locks: [Lock]

    init(_ locks: [Lock]) { self.locks = locks }

    deinit { _ = Lockfile.release(locks) }

    func heartbeat(every interval: Duration?, clock: some Clock<Duration>) async -> FileError? {
        switch interval {
        case let interval?: await AsyncTimerSequence(interval: interval, clock: clock).compactMap { _ in await self.renew() }.first { _ in true }
        case nil: nil
        }
    }

    private func renew() -> FileError? {
        locks.indices.lazy.compactMap { [self] index in
            do throws(FileError) {
                locks[index] = try locks[index].updated()
                return nil
            } catch { return error }
        }.first { _ in true }
    }

    func takeLocks() -> [Lock] { exchange(&locks, with: []) }
}
