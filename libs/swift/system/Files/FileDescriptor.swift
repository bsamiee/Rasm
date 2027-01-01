internal import Algorithms
public import Concurrency
internal import Darwin
public import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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
            let command: Int32 =
                switch self {
                case .full: F_FULLFSYNC
                case .barrier: F_BARRIERFSYNC
                }
            do throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, command) } } catch
                where [.notSupported, .invalidArgument, .inappropriateIOCTLForDevice, .operationNotSupportedByDevice].contains(error)
            { _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
        }
    }

    public enum LockKind: Sendable {
        case shared
        case exclusive

        fileprivate var operation: Int32 {
            switch self {
            case .shared: LOCK_SH
            case .exclusive: LOCK_EX
            }
        }
    }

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

    package func duplicate(minimum: Int32) throws(Errno) -> OwnedFileDescriptor {
        OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_DUPFD_CLOEXEC, minimum) }))
    }

    // --- [CONTENT]

    public func readData(fromAbsoluteOffset offset: Int64, length: Int) throws(Errno) -> Data {
        try Errno.require(length >= 0, .invalidArgument)
        return try unsafe Data(count: length) { buffer throws(Errno) in try fileCall(retryingInterrupts: true) { unsafe Darwin.pread(rawValue, buffer.baseAddress, buffer.count, off_t(offset)) } }
    }

    public func chunks(ofSize chunkSize: Int? = nil, queue: DispatchQueue = .global()) -> ThrowingStream<Data, Errno> {
        do throws(Errno) { return try ChunkReader(duplicate(minimum: 0), chunkSize: chunkSize, queue: queue).chunks } catch { return ThrowingStream(unfolding: { () throws(Errno) in throw error }) }
    }

    public func clone(to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, options: CloneOptions = []) throws(Errno) {
        _ = try fileCall { unsafe destination.withPlatformString { path in unsafe fclonefileat(rawValue, directory.rawValue, path, options.rawValue) } }
    }

    public static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        switch descriptors.first {
        case nil: return
        case let only? where descriptors.dropFirst().isEmpty: try flush.synchronize(only)
        case .some:
            let devices = try descriptors.map { descriptor throws(Errno) in (try descriptor.stat().deviceID, descriptor) }
            let last = Set(Dictionary(devices) { _, last in last }.values)
            try descriptors.lazy.filter { !last.contains($0) }.forEach { descriptor throws(Errno) in _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
            try last.forEach(flush.synchronize)
        }
    }

    package func suppressBrokenPipeSignal() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_SETNOSIGPIPE, 1) } }

    // --- [OBSERVATION]

    public func changes(_ watched: Changes) throws(Errno) -> AsyncStream<Changes> { try duplicate(minimum: 0).watch(watched).changes }

    // --- [LOCKING]

    public func lock(_ kind: LockKind) async throws(Errno) {
        try Errno.require(!Task.isCancelled, .canceled)
        let watch = try tryLock(kind) ? nil : duplicate(minimum: 0).watch(.unlocked)
        defer { await watch?.end() }
        let grant = await watch?.changes.map { _ in
            Result { () throws(Errno) in
                try Errno.require(!Task.isCancelled, .canceled)
                return try tryLock(kind)
            }
        }.first { attempt in attempt != .success(false) }
        try Errno.require(grant?.get() ?? (watch == nil), .canceled)
    }

    public func tryLock(_ kind: LockKind) throws(Errno) -> Bool {
        do throws(Errno) {
            _ = try fileCall(retryingInterrupts: true) { flock(rawValue, kind.operation | LOCK_NB) }
            return true
        } catch where error == .wouldBlock { return false }
    }

    public func unlock() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { flock(rawValue, LOCK_UN) } }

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
        let outcome = (0..<max(1, attempts ?? 8)).firstNonNil { _ -> Result<Data, Errno>? in
            let attempt = Result { () throws(Errno) in
                let count = try fileCall { unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0)) }
                return count == 0 ? Data() : try unsafe Data(count: count) { buffer throws(Errno) in try fileCall { unsafe read(buffer) } }
            }
            return attempt.failure == .outOfRange ? nil : attempt
        }
        return try (outcome ?? .failure(.outOfRange)).get()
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

    package consuming func watch(_ watched: FileDescriptor.Changes) -> (changes: AsyncStream<FileDescriptor.Changes>, end: @Sendable () async -> Void) {
        let closed = Deferred<Void, Never>()
        let (changes, continuation) = AsyncStream<FileDescriptor.Changes>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deliver = { @Sendable (seen: FileDescriptor.Changes) in
            switch continuation.yield(seen) {
            case .dropped(let unread): continuation.yield(seen.union(unread))
            default: ()
            }
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor.rawValue, eventMask: DispatchSource.FileSystemEvent(rawValue: watched.rawValue))
        source.setRegistrationHandler { deliver([]) }
        source.setEventHandler { deliver(FileDescriptor.Changes(rawValue: source.data.rawValue)) }
        closeOnCancellation(of: source, notifying: closed)
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return (
            changes,
            {
                continuation.finish()
                _ = await closed.wait()
            }
        )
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
        let owner = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: [.create, .closeOnExec], permissions: permissions))
        try await owner.descriptor.lock(kind)
        return owner
    }

    public static func tryOpenLocked(at path: FilePath, kind: FileDescriptor.LockKind = .exclusive, permissions: FilePermissions = .ownerReadWrite) throws(Errno) -> OwnedFileDescriptor? {
        let options: FileDescriptor.OpenOptions = [.create, .closeOnExec, .nonBlocking, kind == .shared ? .sharedLock : .exclusiveLock]
        do throws(Errno) { return OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: options, permissions: permissions)) } catch .wouldBlock {
            return nil
        }
    }
}

package final class ChunkReader: Sendable {
    private enum State: Sendable {
        case suspended
        case reading(Deferred<Data?, Errno>)
        case ended(tail: Data?, failure: Errno?)
        case closed(isExhausted: Bool)

        var isLive: Bool {
            switch self {
            case .suspended, .reading: true
            case .ended, .closed: false
            }
        }

        mutating func claim() -> Result<Data?, Errno> {
            switch self {
            case .ended(let tail?, let failure):
                self = .ended(tail: nil, failure: failure)
                return .success(tail)
            case .ended(nil, let failure):
                self = .closed(isExhausted: failure == nil)
                return failure.map(Result.failure) ?? .success(nil)
            case .suspended, .reading, .closed: return .success(nil)
            }
        }
    }

    private let descriptor: FileDescriptor
    private let source: any DispatchSourceProtocol & Sendable
    private let fifo: (ready: @Sendable () -> Void, blocking: Bool, waiter: DispatchQueue, interrupt: FileDescriptor)?
    private let chunkSize: Int
    private let queue: DispatchQueue
    let closed: Deferred<Void, Never>?
    private let state = Mutex<State>(.suspended)

    fileprivate init(_ file: consuming OwnedFileDescriptor, chunkSize: Int?, queue: DispatchQueue, closed: Deferred<Void, Never>? = nil) throws(Errno) {
        descriptor = file.descriptor
        let status = try file.descriptor.stat()
        let blockSize = max(1, status.preferredIOBlockSize)
        self.chunkSize = max(1, chunkSize ?? blockSize)
        self.queue = DispatchQueue(label: String(reflecting: ChunkReader.self), target: queue)
        self.closed = closed
        switch status.type {
        case .fifo where status.deviceID.rawValue != 0:
            let number = file.descriptor.rawValue
            let flags = try fileCall { fcntl(number, F_GETFL) }
            let ends = try FileDescriptor.pipe(options: .closeOnExec)
            let waiter = DispatchQueue(label: String(reflecting: fd_set.self))
            let ready = DispatchSource.makeUserDataReplaceSource(queue: self.queue)
            fifo = ({ ready.replace(data: UInt(blockSize)) }, flags & O_NONBLOCK == 0, waiter, ends.readEnd)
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

    package var exhausted: Bool { state.withLock { state in if case .closed(isExhausted: true) = state { true } else { false } } }
    package var chunks: ThrowingStream<Data, Errno> { ThrowingStream(pulling: next) }

    // --- [DEMAND]

    private func next() async -> Result<Data?, Errno> {
        let reply = Deferred<Data?, Errno>()
        return await withTaskCancellationHandler {
            let answer = state.withLock { state -> Result<Data?, Errno>? in
                switch state {
                case _ where Task.isCancelled: return .success(nil)
                case .reading: return .failure(.invalidArgument)
                case .suspended:
                    state = .reading(reply)
                    requestFIFO()
                    source.resume()
                    return nil
                case .ended, .closed: return state.claim()
                }
            }
            return switch answer {
            case let answer?: answer
            case nil: await reply.wait()
            }
        } onCancel: {
            end(as: .closed(isExhausted: false), for: reply)
        }
    }

    private func requestFIFO(afterWouldBlock: Bool = false) {
        switch fifo {
        case nil: return
        case let fifo? where !fifo.blocking && !afterWouldBlock: fifo.ready()
        case let fifo?:
            fifo.waiter.async { [weak self, descriptor] in
                let highest = max(descriptor.rawValue, fifo.interrupt.rawValue)
                let width = CInt(MemoryLayout<fd_set>.stride * UInt8.bitWidth)
                do throws(Errno) {
                    _ = try fileCall(retryingInterrupts: true) {
                        var readers = Array(repeating: fd_set(), count: Int(highest / width) + 1)
                        [descriptor.rawValue, fifo.interrupt.rawValue].forEach { number in unsafe __darwin_fd_set(number % width, &readers[Int(number / width)]) }
                        return unsafe Darwin.select(highest + 1, &readers, nil, nil, nil)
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
        let count = max(1, min(Int(clamping: source.data), chunkSize))
        switch Result(catching: { () throws(Errno) in try unsafe Data(count: count, reading: read) }) {
        case .success(let chunk) where !chunk.isEmpty:
            state.withLock { state -> Deferred<Data?, Errno>? in
                switch state {
                case .reading(let reply):
                    state = .suspended
                    source.suspend()
                    return reply
                case .suspended, .ended, .closed: return nil
                }
            }?.resolve(with: .success(chunk))
        case .failure(.wouldBlock): requestFIFO(afterWouldBlock: true)
        case .success: end(as: .ended(tail: nil, failure: nil))
        case .failure(let failure): end(as: .ended(tail: nil, failure: failure))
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
            let last = state.withLock(\.isLive) ? ending(descriptor) : nil
            end(as: .ended(tail: last?.tail, failure: last?.failure))
        }
    }

    package func close() async {
        stop()
        _ = await closed?.wait()
    }

    func stop() { end(as: .closed(isExhausted: false)) }

    private func end(as next: State, for demand: Deferred<Data?, Errno>? = nil) {
        let deliver = state.withLock { state -> (@Sendable () -> Void)? in
            switch (state, next) {
            case (.suspended, _) where demand == nil:
                state = next
                source.cancel()
                source.resume()
                return nil
            case (.reading(let reply), _) where demand == nil || demand === reply:
                state = next
                source.cancel()
                let answer = state.claim()
                return { reply.resolve(with: answer) }
            case (.ended(_, nil), .closed) where demand == nil:
                state = next
                return nil
            case (.suspended, _), (.reading, _), (.ended, _), (.closed, _): return nil
            }
        }
        deliver?()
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
