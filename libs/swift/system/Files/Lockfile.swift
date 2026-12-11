internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
package import Errors
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

private enum AcquireOutcome {
    case acquired([Lock])
    case blocked(held: [Lock], target: Lockfile, failure: DomainError<FileReason>)
}

private enum RaceOutcome<Value: Sendable, Failure: Error>: Sendable {
    case body(Result<Value, Failure>)
    case lost(DomainError<FileReason>)
}

package struct Lockfile: Sendable {
    let url: URL
    let stale: Duration
    let update: Duration

    package init(_ url: URL, stale: Duration = .seconds(10), update: Duration? = nil) {
        self.url = url
        self.stale = max(stale, .seconds(2))
        self.update = max(min(update ?? self.stale / 2, self.stale / 2), .seconds(1))
    }

    package static func withLocks<Value: Sendable, Failure: Error>(
        _ lockfiles: [Self],
        within deadline: Duration = .zero,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
        wallClock: @escaping @Sendable () -> Date = { .now },
        releaseEvents: @escaping @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?> = defaultReleaseEvents,
        _ body: @escaping @Sendable () async throws(Failure) -> Value,
    ) async throws(AggregateError<DomainError<FileReason>>) -> (outcome: Result<Value, Failure>, released: AggregateError<DomainError<FileReason>>?) {
        let holder = try await acquire(
            lockfiles,
            until: clock.now.advanced(by: deadline),
            clock: clock,
            wallClock: wallClock,
            releaseEvents: releaseEvents,
        )
        let outcome: RaceOutcome<Value, Failure> =
            if let interval = lockfiles.map(\.update).min() {
                await Task.race { () async -> RaceOutcome<Value, Failure> in
                    .body(await Result { () async throws(Failure) -> Value in try await body() })
                } until: { () async -> Result<RaceOutcome<Value, Failure>, Never>? in
                    await holder.heartbeat(every: interval, clock: clock).map { error in .success(.lost(error)) }
                }
            } else {
                .body(await Result { () async throws(Failure) -> Value in try await body() })
            }
        let released: AggregateError<DomainError<FileReason>>? = release(await holder.locks)
        return switch outcome {
            case .body(let result):
                (outcome: result, released: released)
            case .lost(let error):
                throw AggregateError(first: error, remaining: released?.errors ?? [])
        }
    }

    private static func defaultReleaseEvents(_ descriptor: FileDescriptor) throws(Errno) -> AsyncStream<UInt?> {
        try FileEvent.events(of: descriptor, eventMask: [.delete, .rename, .attrib])
    }

    private static func acquireBatch(_ lockfiles: [Self], now: Date) -> AcquireOutcome {
        var held: [Lock] = []
        held.reserveCapacity(lockfiles.count)
        for next in lockfiles {
            do throws(DomainError<FileReason>) {
                held.append(try Lock.acquire(next, now: now))
            } catch {
                return .blocked(held: held, target: next, failure: error)
            }
        }
        return .acquired(held)
    }

    private static func acquire<C: Clock<Duration> & Sendable>(
        _ lockfiles: [Self],
        until ends: C.Instant,
        clock: C,
        wallClock: @escaping @Sendable () -> Date,
        releaseEvents: @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>,
    ) async throws(AggregateError<DomainError<FileReason>>) -> Holder {
        while true {
            switch acquireBatch(lockfiles, now: wallClock()) {
                case .acquired(let locks):
                    return Holder(locks)
                case .blocked(let held, let target, let failure):
                    let released: AggregateError<DomainError<FileReason>>? = release(held)
                    guard failure.reason.is(\.alreadyLocked), released == nil, clock.now < ends else {
                        throw AggregateError(first: failure, remaining: released?.errors ?? [])
                    }
                    do throws(DomainError<FileReason>) {
                        try await target.waitForRelease(until: ends, clock: clock, wallClock: wallClock, releaseEvents: releaseEvents)
                    } catch {
                        throw AggregateError(first: error)
                    }
            }
        }
    }

    private func openReleaseEvents(
        _ descriptor: FileDescriptor,
        using releaseEvents: @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>,
    ) throws(DomainError<FileReason>) -> AsyncStream<UInt?> {
        do throws(Errno) {
            return try releaseEvents(descriptor)
        } catch {
            throw DomainError<FileReason>(file: url, error)
        }
    }

    private func waitForRelease<C: Clock<Duration> & Sendable>(
        until ends: C.Instant,
        clock: C,
        wallClock: @Sendable () -> Date,
        releaseEvents: @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>,
    ) async throws(DomainError<FileReason>) {
        let opened: (descriptor: FileDescriptor, stat: Stat)? = try DomainError<FileReason>.ifPresent(url) { () throws -> (FileDescriptor, Stat) in
            let descriptor = try FileDescriptor.open(url.filePath, .readOnly, options: [.eventOnly, .closeOnExec])
            do throws(Errno) {
                return (descriptor, try descriptor.stat())
            } catch {
                try AggregateError.withCleanup({ () throws -> Never in throw error }, cleanup: { try descriptor.closeTyped() })
            }
        }
        guard case (let rawWatched, let held)? = opened else { return }
        let watched = OwnedFileDescriptor(rawWatched)
        let remaining: Duration = Duration(held.st_mtim) + stale - .seconds(wallClock().timeIntervalSince1970)
        guard remaining > .zero else {
            do throws(Errno) { try watched.close() } catch { throw DomainError<FileReason>(file: url, error) }
            return
        }
        let wake: C.Instant = min(ends, clock.now.advanced(by: remaining))
        try await watched.closing(
            { descriptor async throws(DomainError<FileReason>) in
                let stream = try openReleaseEvents(descriptor, using: releaseEvents)
                try await Task.race { () async throws(DomainError<FileReason>) in
                    for await event in stream {
                        guard event == nil, try Lock.read(url)?.inode == held.inode else { return }
                    }
                    throw DomainError<FileReason>(file: url, reason: .cancelled)
                } against: { () async throws(DomainError<FileReason>) in
                    do { try await clock.sleep(until: wake, tolerance: nil) } catch { throw DomainError<FileReason>(file: url, reason: .cancelled) }
                }
            },
            mapClose: { error in DomainError<FileReason>(file: url, error) },
            combine: { primary, closing in DomainError<FileReason>(file: url, AggregateError(first: primary, remaining: [closing])) },
        )
    }

    private static func release(_ locks: [Lock]) -> AggregateError<DomainError<FileReason>>? {
        let failures: [DomainError<FileReason>] = locks.reversed().compactMap { lock in
            do throws(DomainError<FileReason>) {
                try lock.release()
                return nil
            } catch {
                return error
            }
        }
        return AggregateError(failures)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct Lock: Sendable {
    let url: URL
    let descriptor: FileDescriptor
    let inode: Inode
    let modified: Duration

    static func acquire(_ lockfile: Lockfile, now: Date) throws(DomainError<FileReason>) -> Self {
        do throws(DomainError<FileReason>) {
            try create(lockfile.url)
        } catch let failure where failure.reason.is(\.alreadyLocked) {
            let current = Duration.seconds(now.timeIntervalSince1970)
            switch try read(lockfile.url).map({ (stat: Stat) -> Duration in Duration(stat.st_mtim) }) {
                case .some(let modified) where modified >= current - lockfile.stale: throw failure
                case .some: try remove(lockfile.url)
                case .none: break
            }
            try create(lockfile.url)
        }
        guard
            let descriptor = try DomainError<FileReason>.ifPresent(
                lockfile.url,
                { () throws -> FileDescriptor in try FileDescriptor.open(lockfile.url.filePath, .readOnly, options: [.eventOnly, .closeOnExec]) },
            )
        else {
            try AggregateError.withCleanup(
                { () throws(DomainError<FileReason>) -> Never in throw DomainError<FileReason>(file: lockfile.url, reason: .lockLost) },
                cleanup: { () throws(DomainError<FileReason>) in try remove(lockfile.url) },
                combine: { primary, cleanup in DomainError<FileReason>(file: lockfile.url, AggregateError(first: primary, remaining: [cleanup])) },
            )
        }
        do throws(DomainError<FileReason>) {
            guard let stat = try DomainError<FileReason>.ifPresent(lockfile.url, { try descriptor.stat() }), stat.type == .directory else {
                throw DomainError<FileReason>(file: lockfile.url, reason: .lockLost)
            }
            return Self(url: lockfile.url, descriptor: descriptor, inode: stat.inode, modified: Duration(stat.st_mtim))
        } catch {
            try AggregateError.withCleanup(
                { () throws(DomainError<FileReason>) -> Never in
                    try OwnedFileDescriptor(descriptor).closing(
                        { _ throws(DomainError<FileReason>) -> Never in throw error },
                        mapClose: { closeError in DomainError<FileReason>(file: lockfile.url, closeError) },
                        combine: { primary, closing in DomainError<FileReason>(file: lockfile.url, AggregateError(first: primary, remaining: [closing])) },
                    )
                },
                cleanup: { () throws(DomainError<FileReason>) in
                    guard !error.reason.is(\.lockLost) else { return }
                    try remove(lockfile.url)
                },
                combine: { primary, cleanup in DomainError<FileReason>(file: lockfile.url, AggregateError(first: primary, remaining: [cleanup])) },
            )
        }
    }

    static func read(_ url: URL) throws(DomainError<FileReason>) -> Stat? {
        try DomainError<FileReason>.ifPresent(url) { try url.filePath.stat() }.map { (stat: Stat) throws(DomainError<FileReason>) -> Stat in
            guard stat.type == .directory else { throw DomainError<FileReason>(file: url, reason: .lockLost) }
            return stat
        }
    }

    func held() throws(DomainError<FileReason>) -> Bool {
        try Self.read(url).map { (stat: Stat) -> Bool in stat.inode == inode && Duration(stat.st_mtim) == modified } == true
    }

    func update() throws(DomainError<FileReason>) -> Self {
        guard try held() else { throw DomainError<FileReason>(file: url, reason: .lockLost) }
        guard futimens(descriptor.rawValue, nil) == 0 else {
            let error = Errno(rawValue: errno)
            throw DomainError<FileReason>(file: url, reason: error == .noSuchFileOrDirectory ? .lockLost : .system(error))
        }
        guard let current = try Self.read(url), current.inode == inode else { throw DomainError<FileReason>(file: url, reason: .lockLost) }
        return Self(url: url, descriptor: descriptor, inode: inode, modified: Duration(current.st_mtim))
    }

    func release() throws(DomainError<FileReason>) {
        try AggregateError.withCleanup(
            { () throws(DomainError<FileReason>) in
                guard try held() else { throw DomainError<FileReason>(file: url, reason: .lockLost) }
                try Self.remove(url)
            },
            cleanup: { () throws(DomainError<FileReason>) in
                do throws(Errno) { try descriptor.closeTyped() } catch { throw DomainError<FileReason>(file: url, error) }
            },
            combine: { primary, closing in DomainError<FileReason>(file: url, AggregateError(first: primary, remaining: [closing])) },
        )
    }

    private static func create(_ url: URL) throws(DomainError<FileReason>) {
        guard unsafe mkdir(url.path(percentEncoded: false), FilePermissions.ownerReadWriteExecute.rawValue) != 0 else { return }
        let error = Errno(rawValue: errno)
        throw DomainError<FileReason>(file: url, reason: error == .fileExists ? .alreadyLocked : .system(error))
    }

    private static func remove(_ url: URL) throws(DomainError<FileReason>) {
        _ = try DomainError<FileReason>.ifPresent(url) { guard unsafe rmdir(url.path(percentEncoded: false)) == 0 else { throw Errno(rawValue: errno) } }
    }
}

private actor Holder {
    // --- [STATE]

    private(set) var locks: [Lock]

    init(_ locks: [Lock]) {
        self.locks = locks
    }

    // --- [HEARTBEAT]

    func heartbeat(every interval: Duration, clock: some Clock<Duration> & Sendable) async -> DomainError<FileReason>? {
        for await _ in AsyncTimerSequence(interval: interval, clock: clock) {
            do throws(DomainError<FileReason>) {
                for index in locks.indices { locks[index] = try locks[index].update() }
            } catch {
                return error
            }
        }
        return nil
    }
}
