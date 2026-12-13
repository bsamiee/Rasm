internal import Darwin
public import Dispatch
internal import Encoding
public import Foundation
internal import Synchronization
public import System

// --- [SERVICES] ------------------------------------------------------------------------

public struct OwnedFileDescriptor: ~Copyable, Sendable {
    public let descriptor: FileDescriptor

    public init(_ descriptor: FileDescriptor) { self.descriptor = descriptor }

    deinit { _ = Darwin.close(descriptor.rawValue) }

    public consuming func intoRaw() -> FileDescriptor {
        let raw = descriptor
        discard self
        return raw
    }

    public consuming func close() throws(Errno) { try intoRaw().closeTyped() }

    public consuming func closing<Value>(_ file: URL, _ body: (FileDescriptor) throws(FileError) -> Value) throws(FileError) -> Value {
        try closing(body, mapClose: { code in FileError(.system(code, at: file.filePath)) }, combine: FileError.combined)
    }

    public consuming func closing<Value>(_ file: URL, _ body: (FileDescriptor) async throws(FileError) -> Value) async throws(FileError) -> Value {
        try await closing(body, mapClose: { code in FileError(.system(code, at: file.filePath)) }, combine: FileError.combined)
    }

    public consuming func closing<Value, Failure: Error>(
        _ body: (FileDescriptor) throws(Failure) -> Value, mapClose: (Errno) -> Failure, combine: (Failure, Failure) -> Failure
    ) throws(Failure) -> Value {
        let raw = intoRaw()
        return try AggregateError.withCleanup(
            { () throws(Failure) in try body(raw) }, cleanup: { () throws(Failure) in do throws(Errno) { try raw.closeTyped() } catch { throw mapClose(error) } }, combine: combine)
    }

    public consuming func closing<Value, Failure: Error>(
        _ body: (FileDescriptor) async throws(Failure) -> Value, mapClose: (Errno) -> Failure, combine: (Failure, Failure) -> Failure
    ) async throws(Failure) -> Value {
        let raw = intoRaw()
        return try await AggregateError.withCleanup(
            { () async throws(Failure) in try await body(raw) }, cleanup: { () async throws(Failure) in do throws(Errno) { try raw.closeTyped() } catch { throw mapClose(error) } }, combine: combine)
    }
}

private final class ChunkReader: Sendable {
    // --- [STATE]

    private enum State {
        case inactive
        case suspended
        case reading(CheckedContinuation<Result<Data, Errno>?, Never>)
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

    // --- [READING]

    func next() async -> Result<Data, Errno>? {
        await withCheckedContinuation { reply in
            let closed = state.withLock { state -> CheckedContinuation<Result<Data, Errno>?, Never>? in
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
            closed?.resume(returning: nil)
        }
    }

    private func readAvailable() {
        let waiting = state.withLock { state -> Bool in
            switch state {
            case .reading: true
            case .inactive, .suspended, .ended: false
            }
        }
        let completion: (CheckedContinuation<Result<Data, Errno>?, Never>, Result<Data, Errno>?)? = waiting ? readNextChunk() : nil
        switch completion {
        case .some((let reply, let outcome)): reply.resume(returning: outcome)
        case nil: ()
        }
    }

    private func readNextChunk() -> (CheckedContinuation<Result<Data, Errno>?, Never>, Result<Data, Errno>?)? {
        let result = Result { () throws(Errno) -> Data? in
            var chunk = Data(count: max(1, min(Int(clamping: source.data), chunkSize)))
            let count = try unsafe chunk.withUnsafeMutableBytes { buffer throws(Errno) in try fileCall(retryingInterrupts: true) { unsafe Darwin.read(descriptor, buffer.baseAddress, buffer.count) } }
            chunk.count = count
            return count == 0 ? nil : chunk
        }
        return state.withLock { state -> (CheckedContinuation<Result<Data, Errno>?, Never>, Result<Data, Errno>?)? in
            switch (state, result) {
            case (.reading, .failure(.wouldBlock)): return nil
            case (.reading(let reply), .success(let data?)):
                state = .suspended
                source.suspend()
                return (reply, .success(data))
            case (.reading(let reply), .success(nil)):
                state = .ended
                source.cancel()
                return (reply, nil)
            case (.reading(let reply), .failure(let error)):
                state = .ended
                source.cancel()
                return (reply, .failure(error))
            case (.inactive, _), (.suspended, _), (.ended, _): return nil
            }
        }
    }

    func stop() {
        let pending = state.withLock { state -> CheckedContinuation<Result<Data, Errno>?, Never>? in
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
        pending?.resume(returning: nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    // --- [OPTIONS]

    public struct ChunkConfiguration: Equatable, Sendable {
        public var chunkSize: Int

        public init(chunkSize: Int = 64 << 10) { self.chunkSize = max(1, chunkSize) }
    }

    @OptionSet<UInt32> public struct CloneOptions {
        public static let noOwnerCopy = Self(rawValue: UInt32(CLONE_NOOWNERCOPY))
        public static let acl = Self(rawValue: UInt32(CLONE_ACL))
        public static let noFollowAny = Self(rawValue: UInt32(CLONE_NOFOLLOW_ANY))
        public static let resolveBeneath = Self(rawValue: UInt32(CLONE_RESOLVE_BENEATH))
    }

    @OptionSet<Int32> public struct ExtendedAttributeOptions {
        public static let create = Self(rawValue: XATTR_CREATE)
        public static let replace = Self(rawValue: XATTR_REPLACE)
        public static let showCompression = Self(rawValue: XATTR_SHOWCOMPRESSION)
    }

    public enum Flush: Sendable {
        case full
        case barrier
    }

    public enum LockKind: Sendable {
        case shared
        case exclusive
    }

    // --- [ENTRIES]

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

    public func path() throws(Errno) -> FilePath {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) -> FilePath in
            switch buffer.baseAddress {
            case nil: throw .ioError
            case let base?:
                _ = try fileCall { unsafe fcntl(rawValue, F_GETPATH, base) }
                return unsafe FilePath(platformString: base)
            }
        }
    }

    // --- [LIFETIME]

    public func closing<Value, Failure: Error>(after operation: () throws(Failure) -> Value, mapClose: (Errno) -> Failure, combine: (Failure, Failure) -> Failure) throws(Failure) -> Value {
        try OwnedFileDescriptor(self).closing({ _ throws(Failure) in try operation() }, mapClose: mapClose, combine: combine)
    }

    // --- [READING]

    public func closeTyped() throws(Errno) { _ = try fileCall { Darwin.close(rawValue) } }

    public func preventInheritance() throws(Errno) {
        let flags = try fileCall { fcntl(rawValue, F_GETFD) }
        _ = try fileCall { fcntl(rawValue, F_SETFD, flags | FD_CLOEXEC) }
    }

    public func readData(fromAbsoluteOffset offset: Int64, length: Int) throws(Errno) -> Data {
        switch (offset, length) {
        case (..<0, _), (_, ..<0): throw .invalidArgument
        case (_, 0): return Data()
        default:
            var data = Data(count: length)
            let count = try unsafe data.withUnsafeMutableBytes { buffer throws(Errno) in
                try fileCall(retryingInterrupts: true) { unsafe Darwin.pread(rawValue, buffer.baseAddress, buffer.count, off_t(offset)) }
            }
            data.count = count
            return data
        }
    }

    public func chunks(configuration: ChunkConfiguration, queue: DispatchQueue = .global()) -> AsyncStream<Result<Data, Errno>> {
        do throws(Errno) {
            let descriptor = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_DUPFD_CLOEXEC, 0) }
            let reader = ChunkReader(descriptor: descriptor, chunkSize: configuration.chunkSize, queue: queue)
            return AsyncStream(unfolding: reader.next, onCancel: reader.stop)
        } catch {
            let (stream, continuation) = AsyncStream<Result<Data, Errno>>.makeStream(bufferingPolicy: .bufferingOldest(1))
            continuation.yield(.failure(error))
            continuation.finish()
            return stream
        }
    }

    public func chunks(ofSize chunkSize: Int = 64 << 10, queue: DispatchQueue = .global()) -> AsyncStream<Result<Data, Errno>> {
        chunks(configuration: ChunkConfiguration(chunkSize: chunkSize), queue: queue)
    }

    // --- [TRANSFER]

    public func clone(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, options: CloneOptions = []) throws(Errno) {
        _ = try fileCall { unsafe destination.withPlatformString { path in unsafe fclonefileat(rawValue, directory?.rawValue ?? AT_FDCWD, path, options.rawValue) } }
    }

    // --- [LOCKING]

    enum LockAttempt: Sendable {
        case acquired
        case contended
    }

    public func lock(_ kind: LockKind) async throws(Errno) {
        switch try tryLock(kind) {
        case .acquired: ()
        case .contended: try await waitForLock(kind)
        }
    }

    private func waitForLock(_ kind: LockKind) async throws(Errno) {
        let events = try FileEvent.events(of: self, eventMask: .funlock)
        let terminal = await events.map { _ in Result { () throws(Errno) in try tryLock(kind) } }.first { attempt in
            switch attempt {
            case .success(.contended): false
            case .success(.acquired), .failure: true
            }
        }
        _ = try (terminal ?? .failure(.canceled)).get()
    }

    public func unlock() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { flock(rawValue, LOCK_UN) } }

    func tryLock(_ kind: LockKind) throws(Errno) -> LockAttempt {
        let operation: Int32 =
            switch kind {
            case .shared: LOCK_SH
            case .exclusive: LOCK_EX
            }
        do { try Task.checkCancellation() } catch { throw .canceled }
        do throws(Errno) {
            _ = try fileCall(retryingInterrupts: true) { flock(rawValue, operation | LOCK_NB) }
            return .acquired
        } catch  where error == .wouldBlock { return .contended }
    }

    // --- [SYNCHRONIZATION]

    public static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        let command: Int32 =
            switch flush {
            case .full: F_FULLFSYNC
            case .barrier: F_BARRIERFSYNC
            }
        let devices: [DeviceID] = try descriptors.map { descriptor throws(Errno) in try descriptor.stat().deviceID }
        let barriers: [DeviceID: FileDescriptor] = Dictionary(zip(devices, descriptors), uniquingKeysWith: { _, last in last })
        let issued = Set(barriers.values)
        try [false, true].reduce(Result<Void, Errno>.success(())) { phase, barrier in
            descriptors.lazy.filter { issued.contains($0) == barrier }.reduce(phase) { result, descriptor in
                result.flatMap { Result { () throws(Errno) in _ = try fileCall(retryingInterrupts: true) { barrier ? fcntl(descriptor.rawValue, command) : fsync(descriptor.rawValue) } } }
            }
        }.get()
    }

    // --- [EXTENDED_ATTRIBUTES]

    public func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = []) throws(Errno) -> Data? {
        do throws(Errno) { return try unsafe Self.sized { buffer in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) } } catch  where error == .attributeNotFound
        { return nil }
    }

    public func extendedAttributeNames(options: ExtendedAttributeOptions = []) throws(Errno) -> [String] {
        let names: Data = try unsafe Self.sized { buffer in unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue) }
        return names.split(separator: 0).map { name in String(decoding: name, as: UTF8.self) }
    }

    public func setExtendedAttribute(_ name: String, to value: Data?, options: ExtendedAttributeOptions = []) throws(Errno) {
        let status: Int32 =
            switch value {
            case let value?: unsafe value.withUnsafeBytes { buffer in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
            case nil: unsafe fremovexattr(rawValue, name, options.rawValue)
            }
        let outcome: Result<Void, Errno> =
            switch (status, value, Errno(rawValue: errno)) {
            case (0, _, _), (_, nil, .attributeNotFound): .success(())
            case (_, _, let failure): .failure(failure)
            }
        try outcome.get()
    }

    private static func sized(_ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        let size = try fileCall { unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0)) }
        switch size {
        case 0: return Data()
        default:
            do throws(Errno) {
                var bytes = Data(count: size)
                let filled = try unsafe bytes.withUnsafeMutableBytes { buffer throws(Errno) in try fileCall { unsafe read(buffer) } }
                bytes.count = filled
                return bytes
            } catch  where error == .outOfRange { return try unsafe sized(read) }
        }
    }
}

func fileCall<Value: BinaryInteger>(retryingInterrupts retry: Bool = false, _ operation: () -> Value) throws(Errno) -> Value {
    try withoutActuallyEscaping(operation) { operation throws(Errno) in
        let terminal = sequence(state: ()) { _ -> Result<Value, Errno>? in
            let status = operation()
            return status >= 0 ? .success(status) : .failure(Errno(rawValue: errno))
        }.first { outcome in
            switch outcome {
            case .failure(.interrupted): !retry
            case .success, .failure: true
            }
        }
        return switch terminal {
        case let outcome?: try outcome.get()
        case nil: preconditionFailure("The syscall must produce an outcome")
        }
    }
}
