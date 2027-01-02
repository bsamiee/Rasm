internal import Algorithms
public import Concurrency
internal import Darwin
public import Dispatch
public import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension FileDescriptor.AccessMode { public static let search = Self(rawValue: O_SEARCH) }

extension FileDescriptor {
    @MemberwiseInit(.public) public struct CloneOptions: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32

        public static let noOwnerCopy = Self(rawValue: UInt32(CLONE_NOOWNERCOPY))
        public static let acl = Self(rawValue: UInt32(CLONE_ACL))
        public static let noFollowAny = Self(rawValue: UInt32(CLONE_NOFOLLOW_ANY))
        public static let resolveBeneath = Self(rawValue: UInt32(CLONE_RESOLVE_BENEATH))
    }

    @MemberwiseInit(.public) public struct ExtendedAttributeOptions: OptionSet, Hashable, Sendable {
        public let rawValue: Int32

        public static let create = Self(rawValue: XATTR_CREATE)
        public static let replace = Self(rawValue: XATTR_REPLACE)
        public static let showCompression = Self(rawValue: XATTR_SHOWCOMPRESSION)
    }

    public enum Flush: Sendable {
        case full
        case barrier

        func synchronize(_ descriptor: FileDescriptor) throws(Errno) {
            let command: Int32 = self == .full ? F_FULLFSYNC : F_BARRIERFSYNC
            do throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, command) } } catch
                where [.notSupported, .invalidArgument, .inappropriateIOCTLForDevice, .operationNotSupportedByDevice].contains(error)
            { _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
        }
    }

    public enum LockKind: Sendable { case shared, exclusive }

    fileprivate enum Acquisition: Sendable { case acquired, replaced }

    @MemberwiseInit(.public) public struct Changes: OptionSet, Hashable, Sendable {
        public let rawValue: DispatchSource.FileSystemEvent.RawValue

        public static let deleted = Self(rawValue: DispatchSource.FileSystemEvent.delete.rawValue)
        public static let written = Self(rawValue: DispatchSource.FileSystemEvent.write.rawValue)
        public static let extended = Self(rawValue: DispatchSource.FileSystemEvent.extend.rawValue)
        public static let attributes = Self(rawValue: DispatchSource.FileSystemEvent.attrib.rawValue)
        public static let linked = Self(rawValue: DispatchSource.FileSystemEvent.link.rawValue)
        public static let renamed = Self(rawValue: DispatchSource.FileSystemEvent.rename.rawValue)
        public static let revoked = Self(rawValue: DispatchSource.FileSystemEvent.revoke.rawValue)
        public static let unlocked = Self(rawValue: DispatchSource.FileSystemEvent.funlock.rawValue)
    }

    public static let workingDirectory = Self(rawValue: AT_FDCWD)

    public func path() throws(Errno) -> FilePath { try FilePath { name, _ in unsafe fcntl(rawValue, F_GETPATH, &name) } }

    // --- [LIFETIME]

    public static func open(
        _ path: FilePath, relativeTo directory: FileDescriptor, _ mode: AccessMode, options: OpenOptions = OpenOptions(), permissions: FilePermissions? = nil, retryOnInterrupt: Bool = true
    ) throws(Errno) -> FileDescriptor {
        try Errno.require(permissions != nil || !options.contains(.create), .invalidArgument)
        return FileDescriptor(
            rawValue: try fileCall(retryingInterrupts: retryOnInterrupt) {
                unsafe path.withPlatformString { name in unsafe openat(directory.rawValue, name, mode.rawValue | options.rawValue, permissions?.rawValue ?? 0) }
            })
    }

    public func preventInheritance() throws(Errno) {
        let flags = try fileCall { fcntl(rawValue, F_GETFD) }
        _ = try fileCall { fcntl(rawValue, F_SETFD, flags | FD_CLOEXEC) }
    }

    public func duplicate(minimum: Int32) throws(Errno) -> OwnedFileDescriptor {
        OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_DUPFD_CLOEXEC, minimum) }))
    }

    // --- [CONTENT]

    public func read(fromAbsoluteOffset offset: Int64, into bytes: consuming MutableRawSpan) throws(Errno) -> Int {
        try Errno.require(offset >= 0 && bytes.byteCount <= Int(CInt.max), .invalidArgument)
        return try bytes.withUnsafeMutableBytes { buffer throws(Errno) in try fileCall(retryingInterrupts: true) { unsafe Darwin.pread(rawValue, buffer.baseAddress, buffer.count, off_t(offset)) } }
    }

    public func readData(fromAbsoluteOffset offset: Int64, length: Int) throws(Errno) -> Data {
        try Errno.require(offset >= 0 && (0...Int(CInt.max)).contains(length), .invalidArgument)
        var data = Data(count: length)
        let read = try read(fromAbsoluteOffset: offset, into: data.mutableBytes)
        data.count = read
        return data
    }

    public func chunks(ofSize chunkSize: Int? = nil, queue: DispatchQueue = .global()) -> ThrowingStream<Data, Errno> {
        do throws(Errno) { return try ChunkReader(duplicate(minimum: 0), chunkSize: chunkSize, queue: queue).chunks } catch { return ThrowingStream(pulling: { .failure(error) }) }
    }

    public func clone(to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, options: CloneOptions = []) throws(Errno) {
        _ = try fileCall { unsafe destination.withPlatformString { path in unsafe fclonefileat(rawValue, directory.rawValue, path, options.rawValue) } }
    }

    public static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        switch descriptors.first {
        case nil: return
        case let only? where descriptors.dropFirst().isEmpty: try flush.synchronize(only)
        case .some:
            let devices = try Dictionary(grouping: descriptors.lazy.uniqued()) { descriptor throws(Errno) in try descriptor.stat().deviceID }.values
            try devices.lazy.flatMap { $0.dropLast() }.forEach { descriptor throws(Errno) in _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
            try devices.lazy.compactMap(\.last).forEach(flush.synchronize)
        }
    }

    public func suppressBrokenPipeSignal() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_SETNOSIGPIPE, 1) } }

    // --- [LOCKING]

    public func lock(_ kind: LockKind) async throws(Errno) { _ = try await acquire(kind, at: nil) }

    fileprivate func acquire(_ kind: LockKind, at named: (path: FilePath, identity: Stat.Identity)?) async throws(Errno) -> Acquisition {
        try Errno.require(!Task.isCancelled, .canceled)
        let watch = try tryLock(kind) ? nil : duplicate(minimum: 0).watch(named == nil ? .unlocked : [.unlocked, .deleted, .renamed, .linked, .revoked])
        defer { await watch?.end() }
        @Sendable func wait(_ changes: AsyncStream<Changes>) async throws(Errno) -> Acquisition {
            var events = changes.makeAsyncIterator()
            while await events.next() != nil {
                try Errno.require(!Task.isCancelled, .canceled)
                switch named {
                case _ where try tryLock(kind): return .acquired
                case let name? where try name.path.status()?.identity != name.identity: return .replaced
                default: continue
                }
            }
            throw .canceled
        }
        switch (watch?.changes, named) {
        case (nil, _): return .acquired
        case (let changes?, nil): return try await wait(changes)
        case (let changes?, let name?):
            return try await Task.race(
                { () async throws(Errno) in try await wait(changes) },
                against: { () async -> Result<Acquisition, Errno>? in
                    var route = FileEvent.changes(of: [name.path.url]).results().makeAsyncIterator()
                    while case .success? = await route.next(isolation: nil), !Task.isCancelled {
                        let current = Result { () throws(Errno) in try name.path.status()?.identity }
                        switch current {
                        case .success(let identity) where identity == name.identity: continue
                        default: return current.map { _ in .replaced }
                        }
                    }
                    return nil
                })
        }
    }

    public func tryLock(_ kind: LockKind) throws(Errno) -> Bool {
        do throws(Errno) {
            _ = try fileCall(retryingInterrupts: true) { flock(rawValue, (kind == .shared ? LOCK_SH : LOCK_EX) | LOCK_NB) }
            return true
        } catch where error == .wouldBlock { return false }
    }

    public func unlock() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { flock(rawValue, LOCK_UN) } }

    public func withLock<Value: ~Copyable, Failure: AggregateError & ClassifyingError>(_ kind: LockKind, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        try Failure.catching { try Errno.require(try tryLock(kind), .wouldBlock) }
        return try Failure.withCleanup(body) { () throws(Failure) in try Failure.catching(unlock) }
    }

    // --- [EXTENDED_ATTRIBUTES]

    public func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = [], attempts: Int? = nil) throws(Errno) -> Data? {
        do throws(Errno) { return try unsafe Self.sized(attempts: attempts) { buffer in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) } } catch
            where error == .attributeNotFound
        { return nil }
    }

    public func extendedAttributeNames(options: ExtendedAttributeOptions = [], attempts: Int? = nil) throws(Errno) -> [String] {
        let names = try unsafe Self.sized(attempts: attempts) { buffer in unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue) }
        return names.split(separator: 0).map { name in String(decoding: name, as: UTF8.self) }
    }

    public func setExtendedAttribute(_ name: String, to value: Data?, options: ExtendedAttributeOptions = []) throws(Errno) {
        do throws(Errno) {
            _ = try fileCall {
                switch value {
                case let value?: unsafe value.withUnsafeBytes { buffer in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
                case nil: unsafe fremovexattr(rawValue, name, options.rawValue)
                }
            }
        } catch where error == .attributeNotFound && value == nil {}
    }

    private static func sized(attempts: Int?, _ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        var remaining = max(1, attempts ?? .max)
        var previous = 0
        while case let count = try fileCall(retryingInterrupts: true, { unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0)) }), count > 0 {
            do throws(Errno) { return try unsafe Data(count: count) { buffer throws(Errno) in try fileCall(retryingInterrupts: true) { unsafe read(buffer) } } } catch .outOfRange
                where remaining > 1 && (attempts != nil || count > previous)
            {
                try Errno.require(!Task.isCancelled, .canceled)
                remaining -= 1
                previous = count
            }
        }
        return Data()
    }
}

@MemberwiseInit(.public) public struct OwnedFileDescriptor: ~Copyable, Sendable {
    @Init(label: "_") public let descriptor: FileDescriptor

    deinit { _ = Darwin.close(descriptor.rawValue) }

    public consuming func relinquish() -> FileDescriptor {
        let relinquished = descriptor
        discard self
        return relinquished
    }

    public consuming func close() throws(Errno) {
        let relinquished = relinquish()
        _ = try fileCall { Darwin.close(relinquished.rawValue) }
    }

    consuming func close(at path: FilePath) -> FileError? {
        do throws(Errno) {
            try close()
            return nil
        } catch { return .system(error, at: path) }
    }

    public consuming func watch(_ watched: FileDescriptor.Changes) -> (changes: AsyncStream<FileDescriptor.Changes>, end: @Sendable () async -> Void) {
        let closed = Deferred<Void, Never>()
        let pending = Atomic<UInt>(0)
        enum Notice: Sendable { case registered, changed }
        let (updates, continuation) = AsyncStream<Notice>.makeStream(bufferingPolicy: .bufferingOldest(2))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor.rawValue, eventMask: DispatchSource.FileSystemEvent(rawValue: watched.rawValue))
        source.setRegistrationHandler { continuation.yield(.registered) }
        source.setEventHandler {
            _ = pending.bitwiseOr(source.data.rawValue, ordering: .relaxed)
            continuation.yield(.changed)
        }
        closeOnCancellation(of: source, notifying: closed)
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        let changes = AsyncStream<FileDescriptor.Changes> {
            var events = updates.compactMap { notice -> FileDescriptor.Changes? in
                switch notice {
                case .registered: return []
                case .changed:
                    let flags = FileDescriptor.Changes(rawValue: pending.exchange(0, ordering: .relaxed))
                    return flags.isEmpty ? nil : flags
                }
            }.makeAsyncIterator()
            return await events.next()
        } onCancel: {
            continuation.finish()
        }
        @Sendable func end() async {
            continuation.finish()
            _ = await closed.wait()
        }
        return (changes, end)
    }

    fileprivate consuming func closeOnCancellation(of source: some DispatchSourceProtocol, notifying closed: Deferred<Void, Never>?) {
        let number = relinquish().rawValue
        source.setCancelHandler {
            _ = Darwin.close(number)
            closed?.resolve()
        }
    }
}

extension OwnedFileDescriptor {
    public static func openLocked(at path: FilePath, kind: FileDescriptor.LockKind = .exclusive, permissions: FilePermissions = .ownerReadWrite) async throws(Errno) -> OwnedFileDescriptor {
        func open() throws(Errno) -> OwnedFileDescriptor {
            try Errno.require(!Task.isCancelled, .canceled)
            return OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: [.create, .closeOnExec], permissions: permissions))
        }
        func acquired(_ file: FileDescriptor) async throws(Errno) -> Bool {
            let identity = try file.stat().identity
            let result = try await file.acquire(kind, at: (path, identity))
            try Errno.require(!Task.isCancelled, .canceled)
            return result == .acquired ? try path.status()?.identity == identity : false
        }
        var owner = try open()
        while try await !acquired(owner.descriptor) {
            try owner.close()
            owner = try open()
        }
        return owner
    }

    public static func tryOpenLocked(at path: FilePath, kind: FileDescriptor.LockKind = .exclusive, permissions: FilePermissions = .ownerReadWrite) throws(Errno) -> OwnedFileDescriptor? {
        let options: FileDescriptor.OpenOptions = [.create, .closeOnExec, .nonBlocking, kind == .shared ? .sharedLock : .exclusiveLock]
        do throws(Errno) {
            let owner = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: options, permissions: permissions))
            try Errno.require(try owner.descriptor.stat().identity == path.status()?.identity, .wouldBlock)
            return owner
        } catch .wouldBlock { return nil }
    }
}

package final class ChunkReader: Sendable {
    private enum Phase: Sendable {
        case suspended, reading, stopped, exhausted
        case ended(tail: Data?, failure: Errno?)

        mutating func claim() -> Result<Data?, Errno> {
            switch self {
            case .ended(let tail?, let failure):
                self = .ended(tail: nil, failure: failure)
                return .success(tail)
            case .ended(nil, let failure):
                self = failure == nil ? .exhausted : .stopped
                return failure.map(Result.failure) ?? .success(nil)
            case .suspended, .reading, .stopped, .exhausted: return .success(nil)
            }
        }
    }

    private struct State: ~Copyable, Sendable {
        var phase = Phase.suspended
        var reply: Continuation<Result<Data?, Errno>, Never>?
        var pulling = false
    }

    private let descriptor: FileDescriptor
    private let source: any DispatchSourceProtocol & Sendable
    private let fifo: (ready: @Sendable () -> Void, blocking: Bool, waiter: DispatchQueue, interrupt: FileDescriptor)?
    private let chunkSize: Int
    private let queue: DispatchQueue
    let closed: Deferred<Void, Never>?
    private let state = Mutex(State())

    fileprivate init(_ file: consuming OwnedFileDescriptor, chunkSize: Int?, queue: DispatchQueue, closed: Deferred<Void, Never>? = nil) throws(Errno) {
        descriptor = file.descriptor
        let status = try file.descriptor.stat()
        let block = max(1, status.preferredIOBlockSize)
        self.chunkSize = max(1, chunkSize ?? block)
        self.queue = DispatchSerialQueue(label: String(reflecting: ChunkReader.self), target: queue)
        self.closed = closed
        switch status.type {
        case .fifo where status.deviceID.rawValue != 0:
            let number = file.descriptor.rawValue
            let flags = try fileCall { fcntl(number, F_GETFL) }
            let ends = try FileDescriptor.pipe(options: .closeOnExec)
            let waiter = DispatchSerialQueue(label: String(reflecting: fd_set.self))
            let ready = DispatchSource.makeUserDataReplaceSource(queue: self.queue)
            fifo = ({ ready.replace(data: UInt(block)) }, flags & O_NONBLOCK == 0, waiter, ends.readEnd)
            source = ready
            let input = file.relinquish()
            ready.setCancelHandler {
                _ = Darwin.close(ends.writeEnd.rawValue)
                waiter.async {
                    _ = Darwin.close(ends.readEnd.rawValue)
                    _ = Darwin.close(input.rawValue)
                    closed?.resolve()
                }
            }
        default:
            fifo = nil
            let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor.rawValue, queue: self.queue)
            source = reader
            file.closeOnCancellation(of: reader, notifying: closed)
        }
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.suspend()
        source.activate()
    }

    package convenience init(input: consuming OwnedFileDescriptor) throws(Errno) { try self.init(input, chunkSize: nil, queue: .global(), closed: Deferred()) }

    package convenience init(pipe: consuming OwnedFileDescriptor) throws(Errno) {
        let number = pipe.descriptor.rawValue
        let flags = try fileCall { fcntl(number, F_GETFL) }
        _ = try fileCall { fcntl(number, F_SETFL, flags | O_NONBLOCK) }
        try self.init(input: pipe)
    }

    deinit { stop() }

    package var exhausted: Bool { state.withLock { state in if case .exhausted = state.phase { true } else { false } } }
    package var chunks: ThrowingStream<Data, Errno> { ThrowingStream(pulling: next) }

    // --- [DEMAND]

    private func next() async -> Result<Data?, Errno> {
        guard state.withLock({ !exchange(&$0.pulling, with: true) }) else { return Task.isCancelled ? .success(nil) : .failure(.invalidArgument) }
        defer { state.withLock { $0.pulling = false } }
        return await withTaskCancellationHandler {
            await withContinuation(of: Result<Data?, Errno>.self) { reply in
                var incoming = Optional.some(reply)
                let answer = state.withLock { state -> Result<Data?, Errno> in
                    switch state.phase {
                    case _ where Task.isCancelled: return .success(nil)
                    case .suspended:
                        state.reply = incoming.take()
                        state.phase = .reading
                        requestFIFO()
                        source.resume()
                    case .reading, .ended, .stopped, .exhausted: break
                    }
                    return state.phase.claim()
                }
                incoming.take()?.resume(returning: answer)
            }
        } onCancel: {
            end(as: .stopped, cancellingPull: true)
        }
    }

    private func requestFIFO(afterWouldBlock: Bool = false) {
        switch fifo {
        case nil: return
        case let fifo? where !fifo.blocking && !afterWouldBlock: fifo.ready()
        case let fifo?:
            fifo.waiter.async { [weak self, descriptor] in
                let input = descriptor.rawValue
                let interrupt = fifo.interrupt.rawValue
                let highest = max(input, interrupt)
                let width = CInt(MemoryLayout<fd_set>.stride * UInt8.bitWidth)
                do throws(Errno) {
                    try withUnsafeTemporaryAllocation(of: fd_set.self, capacity: Int(highest / width) + 1) { readers throws(Errno) in
                        _ = try fileCall(retryingInterrupts: true) {
                            unsafe readers.initialize(repeating: fd_set())
                            unsafe __darwin_fd_set(input % width, &readers[Int(input / width)])
                            unsafe __darwin_fd_set(interrupt % width, &readers[Int(interrupt / width)])
                            return unsafe Darwin.select(highest + 1, readers.baseAddress, nil, nil, nil)
                        }
                    }
                    fifo.ready()
                } catch { self?.end(as: .ended(tail: nil, failure: error)) }
            }
        }
    }

    private func read(_ buffer: UnsafeMutableRawBufferPointer) throws(Errno) -> Int {
        try fileCall(retryingInterrupts: true) { unsafe Darwin.read(descriptor.rawValue, buffer.baseAddress, buffer.count) }
    }

    private func readAvailable() {
        let pending = state.withLock { $0.reply.take() }
        switch consume pending {
        case nil: return
        case let taken?:
            var reply = Optional.some(taken)
            let count = max(1, min(Int(clamping: source.data), chunkSize))
            let result = Result { () throws(Errno) in try unsafe Data(count: count, reading: read) }
            let answer = state.withLock { state -> Result<Data?, Errno> in
                switch (state.phase, result) {
                case (.reading, .success(let chunk)) where !chunk.isEmpty:
                    state.phase = .suspended
                    source.suspend()
                    return .success(chunk)
                case (.reading, .failure(.wouldBlock)):
                    state.reply = reply.take()
                    requestFIFO(afterWouldBlock: true)
                    return .success(nil)
                case (.reading, _):
                    source.cancel()
                    state.phase = .ended(tail: nil, failure: result.failure)
                    return state.phase.claim()
                case (.suspended, _), (.stopped, _), (.exhausted, _), (.ended, _): return state.phase.claim()
                }
            }
            reply.take()?.resume(returning: answer)
        }
    }

    // --- [ENDING]

    package func finish(throwing failure: Errno? = nil) {
        finish { [self] file in
            do throws(Errno) {
                try failure?.raise()
                return try unsafe Self.drain(Errno.require(Int(exactly: file.stat().size), or: .overflow), read: read)
            } catch { return (nil, error) }
        }
    }

    static func drain(_ queued: Int, read: (UnsafeMutableRawBufferPointer) throws(Errno) -> Int) -> (tail: Data?, failure: Errno?) {
        var data = Data(count: max(0, queued))
        var filled = 0
        let failure = Errno.failure { () throws(Errno) in
            try Errno.require(queued >= 0, .ioError)
            try unsafe data.withUnsafeMutableBytes { buffer throws(Errno) in
                while filled < queued, case let count = try unsafe read(UnsafeMutableRawBufferPointer(rebasing: buffer[filled...])), count != 0 {
                    try Errno.require(count > 0 && count <= queued - filled, .ioError)
                    filled += count
                }
            }
        }
        data.count = filled
        return (data.isEmpty ? nil : data, failure == .wouldBlock ? nil : failure)
    }

    func finish(_ ending: @escaping @Sendable (FileDescriptor) -> (tail: Data?, failure: Errno?)) {
        queue.async { [self] in
            switch state.withLock({ $0.phase }) {
            case .suspended, .reading:
                let last = ending(descriptor)
                end(as: .ended(tail: last.tail, failure: last.failure))
            case .ended, .stopped, .exhausted: return
            }
        }
    }

    package func close() async {
        stop()
        _ = await closed?.wait()
    }

    func stop() { end(as: .stopped) }

    private func end(as next: Phase, cancellingPull: Bool = false) {
        var reply: Continuation<Result<Data?, Errno>, Never>?
        let answer = state.withLock { state -> Result<Data?, Errno> in
            switch (state.phase, next) {
            case (.suspended, _) where !cancellingPull:
                state.phase = next
                source.cancel()
                source.resume()
            case (.reading, _):
                state.phase = next
                source.cancel()
                reply = state.reply.take()
                return state.phase.claim()
            case (.ended(_, nil), .stopped) where !cancellingPull: state.phase = next
            default: break
            }
            return .success(nil)
        }
        reply.take()?.resume(returning: answer)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data {
    fileprivate init(count: Int, reading read: (UnsafeMutableRawBufferPointer) throws(Errno) -> Int) throws(Errno) {
        self.init(count: count)
        self.count = try unsafe withUnsafeMutableBytes(read)
    }
}

package func fileCall<Value: BinaryInteger>(retryingInterrupts retry: Bool = false, _ operation: () -> Value) throws(Errno) -> Value {
    var value: Value
    var code: CInt
    repeat { (value, code) = (operation(), errno) } while retry && value < 0 && code == EINTR
    try Errno.require(value >= 0, Errno(rawValue: code))
    return value
}
