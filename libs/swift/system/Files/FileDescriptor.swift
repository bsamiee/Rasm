public import Concurrency
internal import Darwin
public import Dispatch
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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
}

private final class ChunkReader: Sendable {
    private enum State {
        case inactive
        case suspended
        case reading(CheckedContinuation<Result<Data?, Errno>, Never>)
        case ended
    }

    private let descriptor: Int32
    private let source: any DispatchSourceRead
    private let chunkSize: Int
    private let state = Mutex<State>(.inactive)

    init(descriptor: Int32, chunkSize: Int, queue: DispatchQueue) {
        self.descriptor = descriptor
        self.chunkSize = chunkSize
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { _ = Darwin.close(descriptor) }
    }

    deinit { stop() }

    func next() async throws(Errno) -> Data? {
        try await withCheckedContinuation { (reply: CheckedContinuation<Result<Data?, Errno>, Never>) in
            let closed = state.withLock { state -> CheckedContinuation<Result<Data?, Errno>, Never>? in
                switch state {
                case .inactive:
                    state = .reading(reply)
                    source.activate()
                    return nil
                case .suspended:
                    state = .reading(reply)
                    source.resume()
                    return nil
                case .ended: return reply
                case .reading: preconditionFailure("A descriptor stream has one reader")
                }
            }
            closed?.resume(returning: .success(nil))
        }.get()
    }

    private func readAvailable() {
        let waiting = state.withLock { state -> Bool in
            switch state {
            case .reading: true
            case .inactive, .suspended, .ended: false
            }
        }
        switch waiting ? readNextChunk() : nil {
        case let completion?: completion.reply.resume(returning: completion.outcome)
        case nil: ()
        }
    }

    private func readNextChunk() -> (reply: CheckedContinuation<Result<Data?, Errno>, Never>, outcome: Result<Data?, Errno>)? {
        let result = Result { () throws(Errno) -> Data? in
            var chunk = Data(count: max(1, min(Int(clamping: source.data), chunkSize)))
            let count = try unsafe chunk.withUnsafeMutableBytes { buffer throws(Errno) in try fileCall(retryingInterrupts: true) { unsafe Darwin.read(descriptor, buffer.baseAddress, buffer.count) } }
            chunk.count = count
            return count == 0 ? nil : chunk
        }
        let reply = state.withLock { state -> CheckedContinuation<Result<Data?, Errno>, Never>? in
            switch (state, result) {
            case (.reading, .failure(.wouldBlock)), (.inactive, _), (.suspended, _), (.ended, _): return nil
            case (.reading(let reply), .success(.some)):
                state = .suspended
                source.suspend()
                return reply
            case (.reading(let reply), .success(nil)), (.reading(let reply), .failure):
                state = .ended
                source.cancel()
                return reply
            }
        }
        return reply.map { reply in (reply, result) }
    }

    func stop() {
        let pending = state.withLock { state -> CheckedContinuation<Result<Data?, Errno>, Never>? in
            switch exchange(&state, with: .ended) {
            case .inactive:
                source.cancel()
                source.activate()
                return nil
            case .suspended:
                source.cancel()
                source.resume()
                return nil
            case .reading(let reply):
                source.cancel()
                return reply
            case .ended: return nil
            }
        }
        pending?.resume(returning: .success(nil))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func fileCall<Value: BinaryInteger>(retryingInterrupts retry: Bool = false, _ operation: () -> Value) throws(Errno) -> Value {
    let status = operation()
    return switch (status, Errno(rawValue: errno)) {
    case (0..., _): status
    case (_, .interrupted) where retry: try fileCall(retryingInterrupts: retry, operation)
    case (_, let failure): throw failure
    }
}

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

    public func chunks(ofSize chunkSize: Int = 64 << 10, queue: DispatchQueue = .global()) -> ThrowingStream<Data, Errno> {
        do throws(Errno) {
            let descriptor = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_DUPFD_CLOEXEC, 0) }
            let reader = ChunkReader(descriptor: descriptor, chunkSize: max(1, chunkSize), queue: queue)
            return ThrowingStream(unfolding: reader.next, onCancel: reader.stop)
        } catch { return ThrowingStream(unfolding: { () throws(Errno) in throw error }) }
    }

    public func clone(to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, options: CloneOptions = []) throws(Errno) {
        _ = try fileCall { unsafe destination.withPlatformString { path in unsafe fclonefileat(rawValue, directory.rawValue, path, options.rawValue) } }
    }

    public static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        let devices = try descriptors.map { descriptor throws(Errno) in (try descriptor.stat().deviceID, descriptor) }
        let last = Set(Dictionary(devices) { _, last in last }.values)
        _ = try descriptors.filter { descriptor in !last.contains(descriptor) }.map { descriptor throws(Errno) in try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
        _ = try last.map { descriptor throws(Errno) in
            do throws(Errno) { return try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, flush.command) } } catch
                where [.notSupported, .invalidArgument, .inappropriateIOCTLForDevice].contains(error)
            { return try fileCall(retryingInterrupts: true) { fsync(descriptor.rawValue) } }
        }
    }

    // --- [LOCKING]

    public func lock(_ kind: LockKind) async throws(Errno) {
        switch try tryLock(kind) {
        case true: ()
        case false:
            let unlocked = try watch(.unlocked)
            let attempt = await unlocked.changes.map { _ in Result { () throws(Errno) in try tryLock(kind) } }.first { attempt in attempt != .success(false) }
            await unlocked.end()
            _ = try (attempt ?? .failure(.canceled)).get()
        }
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
