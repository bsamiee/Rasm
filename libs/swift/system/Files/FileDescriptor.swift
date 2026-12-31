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

        fileprivate var command: Int32 {
            switch self {
            case .full: F_FULLFSYNC
            case .barrier: F_BARRIERFSYNC
            }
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
        switch permissions {
        case nil where options.contains(.create): throw .invalidArgument
        case let permissions:
            try FileDescriptor(
                rawValue: fileCall(retryingInterrupts: retryOnInterrupt) {
                    unsafe path.withPlatformString { platformPath in unsafe openat(directory.rawValue, platformPath, mode.rawValue | options.rawValue, permissions?.rawValue ?? 0) }
                })
        }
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
        switch length {
        case ..<0: throw .invalidArgument
        default:
            var data = Data(count: length)
            data.count = try unsafe data.withUnsafeMutableBytes { buffer throws(Errno) in
                try fileCall(retryingInterrupts: true) { unsafe Darwin.pread(rawValue, buffer.baseAddress, buffer.count, off_t(offset)) }
            }
            return data
        }
    }

    public func chunks(ofSize chunkSize: Int? = nil, queue: DispatchQueue = .global()) -> ThrowingStream<Data, Errno> {
        do throws(Errno) {
            let size =
                switch chunkSize {
                case let requested?: requested
                case nil: try stat().preferredIOBlockSize
                }
            return ChunkReader(try duplicate(minimum: 0), chunkSize: size, queue: queue).chunks
        } catch { return ThrowingStream(unfolding: { () throws(Errno) in throw error }) }
    }

    public func clone(to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, options: CloneOptions = []) throws(Errno) {
        _ = try fileCall { unsafe destination.withPlatformString { path in unsafe fclonefileat(rawValue, directory.rawValue, path, options.rawValue) } }
    }

    public static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        let last =
            try descriptors.dropFirst().isEmpty
            ? Set(descriptors) : Set(Dictionary(descriptors.map { descriptor throws(Errno) in (try descriptor.stat().deviceID, descriptor) }) { _, last in last }.values)
        try descriptors.filter { descriptor in !last.contains(descriptor) }.forEach { descriptor throws(Errno) in _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
        try last.forEach { descriptor throws(Errno) in
            do throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, flush.command) } } catch
                where [.notSupported, .invalidArgument, .inappropriateIOCTLForDevice, .operationNotSupportedByDevice].contains(error)
            { _ = try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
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
        _ = try (grant ?? (watch == nil ? .success(true) : .failure(.canceled))).get()
    }

    public func tryLock(_ kind: LockKind) throws(Errno) -> Bool {
        do throws(Errno) {
            _ = try fileCall(retryingInterrupts: true) { flock(rawValue, kind.operation | LOCK_NB) }
            return true
        } catch where error == .wouldBlock { return false }
    }

    public func unlock() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { flock(rawValue, LOCK_UN) } }

    // --- [EXTENDED_ATTRIBUTES]

    public func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = []) throws(Errno) -> Data? {
        do throws(Errno) { return try unsafe Self.sized { buffer in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) } } catch where error == .attributeNotFound
        { return nil }
    }

    public func extendedAttributeNames(options: ExtendedAttributeOptions = []) throws(Errno) -> [String] {
        let names = try unsafe Self.sized { buffer in unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue) }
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

    private static func sized(attempts: Int = 8, _ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        var bytes = Data(count: try fileCall { unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0)) })
        do throws(Errno) {
            bytes.count = bytes.isEmpty ? 0 : try unsafe bytes.withUnsafeMutableBytes { buffer throws(Errno) in try fileCall { unsafe read(buffer) } }
            return bytes
        } catch where error == .outOfRange && attempts > 1 { return try unsafe sized(attempts: attempts - 1, read) }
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
            case .ended(nil, let failure?):
                self = .closed(isExhausted: false)
                return .failure(failure)
            case .ended(nil, nil):
                self = .closed(isExhausted: true)
                return .success(nil)
            case .suspended, .reading, .closed: return .success(nil)
            }
        }
    }

    private let descriptor: FileDescriptor
    private let source: any DispatchSourceRead
    private let chunkSize: Int
    private let queue: DispatchQueue
    let closed: Deferred<Void, Never>?
    private let state = Mutex<State>(.suspended)

    fileprivate init(_ file: consuming OwnedFileDescriptor, chunkSize: Int, queue: DispatchQueue, closed: Deferred<Void, Never>? = nil) {
        descriptor = file.descriptor
        self.chunkSize = max(1, chunkSize)
        self.queue = DispatchQueue(label: String(reflecting: ChunkReader.self), target: queue)
        self.closed = closed
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor.rawValue, queue: self.queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        file.closeOnCancellation(of: source, notifying: closed)
        source.suspend()
        source.activate()
    }

    package convenience init(input: consuming OwnedFileDescriptor) throws(Errno) {
        let size = try input.descriptor.stat().preferredIOBlockSize
        self.init(input, chunkSize: size, queue: .global(), closed: Deferred())
    }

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

    private func read(_ buffer: UnsafeMutableRawBufferPointer) throws(Errno) -> Int {
        try fileCall(retryingInterrupts: true) { unsafe Darwin.read(descriptor.rawValue, buffer.baseAddress, buffer.count) }
    }

    private func readAvailable() {
        var chunk = Data(count: max(1, min(Int(clamping: source.data), chunkSize)))
        switch Result(catching: { () throws(Errno) in
            chunk.count = try unsafe chunk.withUnsafeMutableBytes(read)
            return chunk.isEmpty ? nil : chunk
        }) {
        case .success(let chunk?):
            state.withLock { state -> Deferred<Data?, Errno>? in
                switch state {
                case .reading(let reply):
                    state = .suspended
                    source.suspend()
                    return reply
                case .suspended, .ended, .closed: return nil
                }
            }?.resolve(with: .success(chunk))
        case .failure(.wouldBlock): ()
        case .success(nil): end(as: .ended(tail: nil, failure: nil))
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
        state.withLock { state -> (@Sendable () -> Void)? in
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
        }?()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func fileCall<Value: BinaryInteger>(retryingInterrupts retry: Bool = false, _ operation: () -> Value) throws(Errno) -> Value {
    func attempt() -> Result<Value, Errno> {
        let (value, code) = (operation(), errno)
        return value < 0 ? .failure(Errno(rawValue: code)) : .success(value)
    }
    let first = attempt()
    let result = withoutActuallyEscaping(attempt) { attempt -> Result<Value, Errno> in
        let attempts = sequence(first: first) { result -> Result<Value, Errno>? in retry && result.failure == .interrupted ? attempt() : nil }
        return attempts.reduce(first) { _, last in last }
    }
    return try result.get()
}
