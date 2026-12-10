import AsyncAlgorithms
import CasePathsCore
import Concurrency
package import Errors
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

private enum AcquireOutcome {
    case acquired([Lock])
    case blocked(held: [Lock], target: Lockfile, failure: FileError)
}

private enum RaceOutcome<Value: Sendable, Failure: Error>: Sendable {
    case body(Result<Value, Failure>)
    case lost(FileError)
}

package struct Lockfile: Sendable {
    package typealias ReleaseEvents = @Sendable (FileDescriptor) throws(Errno) -> AsyncStream<UInt?>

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
        releaseEvents: @escaping ReleaseEvents = defaultReleaseEvents,
        _ body: @escaping @Sendable () async throws(Failure) -> Value,
    ) async throws(AggregateError<FileError>) -> (outcome: Result<Value, Failure>, released: AggregateError<FileError>?) {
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
        let released: AggregateError<FileError>? = release(await holder.locks)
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

    private static func acquireNext(
        _ remaining: ArraySlice<Self>,
        held: [Lock],
        now: Date,
    ) -> AcquireOutcome {
        guard let next = remaining.first else { return .acquired(held) }
        return switch Result(catching: { () throws(FileError) in try Lock.acquire(next, now: now) }) {
            case .success(let lock): acquireNext(remaining.dropFirst(), held: held + [lock], now: now)
            case .failure(let error): .blocked(held: held, target: next, failure: error)
        }
    }

    private static func acquire<C: Clock<Duration> & Sendable>(
        _ lockfiles: [Self],
        until ends: C.Instant,
        clock: C,
        wallClock: @escaping @Sendable () -> Date,
        releaseEvents: ReleaseEvents,
    ) async throws(AggregateError<FileError>) -> Holder {
        switch acquireNext(lockfiles[...], held: [], now: wallClock()) {
            case .acquired(let locks):
                return Holder(locks)
            case .blocked(let held, let target, let failure):
                let released: AggregateError<FileError>? = release(held)
                guard failure.reason.is(\.alreadyLocked), released == nil, clock.now < ends else {
                    throw AggregateError(first: failure, remaining: released?.errors ?? [])
                }
                do throws(FileError) {
                    try await target.waitForRelease(until: ends, clock: clock, wallClock: wallClock, releaseEvents: releaseEvents)
                } catch {
                    throw AggregateError(first: error)
                }
                return try await acquire(lockfiles, until: ends, clock: clock, wallClock: wallClock, releaseEvents: releaseEvents)
        }
    }

    private func waitForRelease<C: Clock<Duration> & Sendable>(
        until ends: C.Instant,
        clock: C,
        wallClock: @Sendable () -> Date,
        releaseEvents: ReleaseEvents,
    ) async throws(FileError) {
        let opened: (descriptor: FileDescriptor, stat: Stat)? = try FileError.ifPresent(url) { () throws -> (FileDescriptor, Stat) in
            let descriptor = try FileDescriptor.open(url.filePath, .readOnly, options: [.eventOnly, .closeOnExec])
            do throws(Errno) {
                return (descriptor, try descriptor.stat())
            } catch {
                if case .failure(let closeError) = Result(catching: { () throws(Errno) in try descriptor.closeTyped() }) {
                    throw AggregateError<any Error>(first: error, remaining: [closeError])
                }
                throw error
            }
        }
        guard case (let watched, let held)? = opened else { return }
        let remaining: Duration = Duration(held.st_mtim) + stale - .seconds(wallClock().timeIntervalSince1970)
        guard remaining > .zero else {
            do throws(Errno) { try watched.closeTyped() } catch { throw FileError(file: url, error) }
            return
        }
        let wake: C.Instant = min(ends, clock.now.advanced(by: remaining))
        let stream: AsyncStream<UInt?> =
            try Result { () throws(Errno) in try releaseEvents(watched) }
            .mapError { error in
                let closeResult = Result { () throws(Errno) in try watched.closeTyped() }
                return switch closeResult {
                    case .success: FileError(file: url, error)
                    case .failure(let closeError): FileError(file: url, AggregateError(first: error, remaining: [closeError]))
                }
            }
            .get()
        let awaited = await Result { () async throws(FileError) in
            try await Task.race { () async throws(FileError) in
                for await event in stream {
                    guard event == nil, try Lock.read(url)?.inode == held.inode else { return }
                }
                throw FileError(file: url, reason: .cancelled)
            } against: { () async throws(FileError) in
                do { try await clock.sleep(until: wake, tolerance: nil) } catch { throw FileError(file: url, reason: .cancelled) }
            }
        }
        let closed = Result { () throws(Errno) in try watched.closeTyped() }.mapError { error in FileError(file: url, error) }
        switch (awaited, closed) {
            case (.success, .success): return
            case (.failure(let error), .success), (.success, .failure(let error)): throw error
            case (.failure(let waitError), .failure(let closeError)): throw FileError(file: url, AggregateError(first: waitError, remaining: [closeError]))
        }
    }

    private static func release(_ locks: [Lock]) -> AggregateError<FileError>? {
        let failures: [FileError] = locks.reversed().compactMap { lock in
            switch Result(catching: { () throws(FileError) in try lock.release() }) {
                case .success: nil
                case .failure(let error): error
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

    static func acquire(_ lockfile: Lockfile, now: Date) throws(FileError) -> Self {
        do throws(FileError) {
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
            let descriptor = try FileError.ifPresent(
                lockfile.url,
                { () throws -> FileDescriptor in try FileDescriptor.open(lockfile.url.filePath, .readOnly, options: [.eventOnly, .closeOnExec]) },
            )
        else {
            let lost = FileError(file: lockfile.url, reason: .lockLost)
            if case .failure(let cleanup) = Result(catching: { () throws(FileError) in try remove(lockfile.url) }) {
                throw FileError(file: lockfile.url, AggregateError(first: lost, remaining: [cleanup]))
            }
            throw lost
        }
        do throws(FileError) {
            guard let stat = try FileError.ifPresent(lockfile.url, { try descriptor.stat() }), stat.type == .directory else {
                throw FileError(file: lockfile.url, reason: .lockLost)
            }
            return Self(url: lockfile.url, descriptor: descriptor, inode: stat.inode, modified: Duration(stat.st_mtim))
        } catch {
            let closeError: FileError? =
                switch Result(catching: { () throws(Errno) in try descriptor.closeTyped() }) {
                    case .success: nil
                    case .failure(let closeErr): FileError(file: lockfile.url, closeErr)
                }
            let removeError: FileError? =
                if !error.reason.is(\.lockLost), case .failure(let cleanup) = Result(catching: { () throws(FileError) in try remove(lockfile.url) }) {
                    cleanup
                } else {
                    nil
                }
            let remaining = [closeError, removeError].compactMap(\.self)
            throw remaining.isEmpty ? error : FileError(file: lockfile.url, AggregateError(first: error, remaining: remaining))
        }
    }

    static func read(_ url: URL) throws(FileError) -> Stat? {
        try FileError.ifPresent(url) { try url.filePath.stat() }.map { (stat: Stat) throws(FileError) -> Stat in
            guard stat.type == .directory else { throw FileError(file: url, reason: .lockLost) }
            return stat
        }
    }

    func held() throws(FileError) -> Bool {
        try Self.read(url).map { (stat: Stat) -> Bool in stat.inode == inode && Duration(stat.st_mtim) == modified } == true
    }

    func update() throws(FileError) -> Self {
        guard try held() else { throw FileError(file: url, reason: .lockLost) }
        guard futimens(descriptor.rawValue, nil) == 0 else {
            let error = Errno(rawValue: errno)
            throw FileError(file: url, reason: error == .noSuchFileOrDirectory ? .lockLost : .system(error))
        }
        guard let current = try Self.read(url), current.inode == inode else { throw FileError(file: url, reason: .lockLost) }
        return Self(url: url, descriptor: descriptor, inode: inode, modified: Duration(current.st_mtim))
    }

    func release() throws(FileError) {
        let removed: Result<Void, FileError> = Result { () throws(FileError) -> Void in
            guard try held() else { throw FileError(file: url, reason: .lockLost) }
            try Self.remove(url)
        }
        let closed: Result<Void, FileError> = Result { () throws(Errno) in try descriptor.closeTyped() }.mapError { error in FileError(file: url, error) }
        switch (removed, closed) {
            case (.success, .success): return
            case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
            case (.failure(let removal), .failure(let closing)): throw FileError(file: url, AggregateError(first: removal, remaining: [closing]))
        }
    }

    private static func create(_ url: URL) throws(FileError) {
        guard unsafe mkdir(url.path(percentEncoded: false), FilePermissions.ownerReadWriteExecute.rawValue) != 0 else { return }
        let error = Errno(rawValue: errno)
        throw FileError(file: url, reason: error == .fileExists ? .alreadyLocked : .system(error))
    }

    private static func remove(_ url: URL) throws(FileError) {
        _ = try FileError.ifPresent(url) { guard unsafe rmdir(url.path(percentEncoded: false)) == 0 else { throw Errno(rawValue: errno) } }
    }
}

private actor Holder {
    // --- [STATE]

    private(set) var locks: [Lock]

    init(_ locks: [Lock]) {
        self.locks = locks
    }

    // --- [HEARTBEAT]

    func heartbeat(every interval: Duration, clock: some Clock<Duration> & Sendable) async -> FileError? {
        for await _ in AsyncTimerSequence(interval: interval, clock: clock) {
            do throws(FileError) {
                for index in locks.indices { locks[index] = try locks[index].update() }
            } catch {
                return error
            }
        }
        return nil
    }
}
