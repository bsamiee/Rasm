internal import Darwin
package import Dispatch
internal import Errors
package import Foundation
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package struct OwnedFileDescriptor: ~Copyable, Sendable {
    package let descriptor: FileDescriptor

    package init(_ descriptor: FileDescriptor) {
        self.descriptor = descriptor
    }

    deinit {
        _ = Darwin.close(descriptor.rawValue)
    }

    package consuming func intoRaw() -> FileDescriptor {
        let raw = descriptor
        discard self
        return raw
    }

    package consuming func close() throws(Errno) {
        try intoRaw().closeTyped()
    }

    package consuming func closing<Value>(_ body: (FileDescriptor) throws -> Value) throws -> Value {
        let raw = intoRaw()
        return try AggregateError.withCleanup({ try body(raw) }, cleanup: { try raw.closeTyped() })
    }

    package consuming func closing<Value, Failure: Error>(
        _ body: (FileDescriptor) throws(Failure) -> Value,
        mapClose: (Errno) -> Failure,
        combine: (Failure, Failure) -> Failure,
    ) throws(Failure) -> Value {
        let raw = intoRaw()
        return try AggregateError.withCleanup(
            { () throws(Failure) in try body(raw) },
            cleanup: { () throws(Failure) in
                do throws(Errno) { try raw.closeTyped() } catch { throw mapClose(error) }
            },
            combine: combine,
        )
    }

    package consuming func closing<Value, Failure: Error>(
        _ body: (FileDescriptor) async throws(Failure) -> Value,
        mapClose: (Errno) -> Failure,
        combine: (Failure, Failure) -> Failure,
    ) async throws(Failure) -> Value {
        let raw = intoRaw()
        return try await AggregateError.withCleanup(
            { () async throws(Failure) in try await body(raw) },
            cleanup: { () async throws(Failure) in
                do throws(Errno) { try raw.closeTyped() } catch { throw mapClose(error) }
            },
            combine: combine,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    // --- [OPTIONS]

    package struct CloneOptions: OptionSet, Sendable {
        package static let noOwnerCopy = Self(rawValue: UInt32(CLONE_NOOWNERCOPY))
        package static let acl = Self(rawValue: UInt32(CLONE_ACL))
        package static let noFollowAny = Self(rawValue: UInt32(CLONE_NOFOLLOW_ANY))
        package static let resolveBeneath = Self(rawValue: UInt32(CLONE_RESOLVE_BENEATH))

        package let rawValue: UInt32

        package init(rawValue: UInt32) {
            self.rawValue = rawValue
        }
    }

    package struct ExtendedAttributeOptions: OptionSet, Sendable {
        package static let create = Self(rawValue: XATTR_CREATE)
        package static let replace = Self(rawValue: XATTR_REPLACE)
        package static let showCompression = Self(rawValue: XATTR_SHOWCOMPRESSION)

        package let rawValue: Int32

        package init(rawValue: Int32) {
            self.rawValue = rawValue
        }
    }

    package enum Flush: Sendable {
        case full
        case barrier
    }

    package enum LockKind: Sendable {
        case shared
        case exclusive
    }

    // --- [ENTRIES]

    package static func open(
        _ path: FilePath,
        relativeTo directory: FileDescriptor,
        _ mode: AccessMode,
        options: OpenOptions = OpenOptions(),
        permissions: FilePermissions? = nil,
        retryOnInterrupt: Bool = true,
    ) throws(Errno) -> FileDescriptor {
        guard permissions != nil || !options.contains(.create) else { throw .invalidArgument }
        let flags = mode.rawValue | options.rawValue
        let modeBits = permissions?.rawValue ?? 0
        while true {
            let descriptor: Int32 = unsafe path.withPlatformString { platformPath in
                unsafe openat(directory.rawValue, platformPath, flags, modeBits)
            }
            if descriptor >= 0 { return FileDescriptor(rawValue: descriptor) }
            let failure = Errno(rawValue: errno)
            guard retryOnInterrupt, failure == .interrupted else { throw failure }
        }
    }

    package func path() throws(Errno) -> FilePath {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) -> FilePath in
            guard let base = buffer.baseAddress else { throw .ioError }
            unsafe buffer.initialize(repeating: 0)
            defer { unsafe buffer.deinitialize() }
            guard unsafe fcntl(rawValue, F_GETPATH, base) != -1 else { throw Errno(rawValue: errno) }
            return unsafe FilePath(platformString: base)
        }
    }

    // --- [LIFETIME]

    package func closing<Value, Failure: Error>(after operation: () throws(Failure) -> Value) throws -> Value {
        try AggregateError.withCleanup(operation, cleanup: close)
    }

    // --- [READING]

    package func closeTyped() throws(Errno) {
        do {
            try close()
        } catch let error as Errno {
            throw error
        } catch {
            throw Errno.ioError
        }
    }

    package func readData(fromAbsoluteOffset offset: Int64, length: Int) throws(Errno) -> Data {
        guard length > 0 else { return Data() }
        var data = Data(count: length)
        let count: Int = try unsafe data.withUnsafeMutableBytes { buffer throws(Errno) in
            while true {
                let readCount = unsafe Darwin.pread(rawValue, buffer.baseAddress, buffer.count, off_t(offset))
                if readCount >= 0 { return readCount }
                let failure = Errno(rawValue: errno)
                guard failure == .interrupted else { throw failure }
            }
        }
        if count < length { data.count = count }
        return data
    }

    package func chunks(
        ofSize chunkSize: Int = 64 << 10,
        queue: DispatchQueue = .global(),
    ) -> AsyncStream<Result<Data, Errno>> {
        let boundedSize = max(1, chunkSize)
        return AsyncStream { continuation in
            let channel = DispatchIO(type: .stream, fileDescriptor: rawValue, queue: queue) { _ in }
            channel.setLimit(lowWater: 1)
            channel.setLimit(highWater: boundedSize)
            continuation.onTermination = { _ in channel.close(flags: .stop) }
            channel.read(offset: 0, length: .max, queue: queue) { done, data, error in
                if let data, !data.isEmpty { continuation.yield(.success(Data(data))) }
                switch (error, done) {
                    case (Errno.canceled.rawValue, _), (0, true):
                        continuation.finish()
                    case (0, false):
                        break
                    case (let code, _):
                        continuation.yield(.failure(Errno(rawValue: code)))
                        continuation.finish()
                }
            }
        }
    }

    // --- [TRANSFER]

    package func clone(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, options: CloneOptions = []) throws(Errno) {
        let cloned: Int32 = unsafe destination.withPlatformString { path in
            unsafe fclonefileat(rawValue, directory?.rawValue ?? AT_FDCWD, path, options.rawValue)
        }
        guard cloned == 0 else { throw Errno(rawValue: errno) }
    }

    // --- [LOCKING]

    package func lock(_ kind: LockKind) async throws(Errno) {
        let operation: Int32 =
            switch kind {
                case .shared: LOCK_SH
                case .exclusive: LOCK_EX
            }
        if try tryLock(operation: operation) { return }
        for await _ in try FileEvent.events(of: self, eventMask: .funlock) {
            guard try !tryLock(operation: operation) else { return }
        }
        throw .canceled
    }

    private func tryLock(operation: Int32) throws(Errno) -> Bool {
        while true {
            if flock(rawValue, operation | LOCK_NB) == 0 { return true }
            let error = Errno(rawValue: errno)
            switch error {
                case .interrupted: continue
                case .wouldBlock: return false
                default: throw error
            }
        }
    }

    // --- [SYNCHRONIZATION]

    package static func synchronize(_ descriptors: some Collection<FileDescriptor>, _ flush: Flush) throws(Errno) {
        let command: Int32 =
            switch flush {
                case .full: F_FULLFSYNC
                case .barrier: F_BARRIERFSYNC
            }
        let devices: [DeviceID] = try descriptors.map { descriptor throws(Errno) in try descriptor.stat().deviceID }
        let barriers: [DeviceID: FileDescriptor] = Dictionary(zip(devices, descriptors), uniquingKeysWith: { _, last in last })
        let issued = Set(barriers.values)
        for descriptor in descriptors where !issued.contains(descriptor) {
            guard fsync(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
        }
        for descriptor in barriers.values {
            guard fcntl(descriptor.rawValue, command) != -1 else { throw Errno(rawValue: errno) }
        }
    }

    // --- [EXTENDED_ATTRIBUTES]

    package func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = []) throws(Errno) -> Data? {
        do throws(Errno) {
            return try unsafe Self.sized { buffer in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
        } catch  where error == .attributeNotFound {
            return nil
        }
    }

    package func extendedAttributeNames(options: ExtendedAttributeOptions = []) throws(Errno) -> [String] {
        let names: Data = try unsafe Self.sized { buffer in
            unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue)
        }
        return names.split(separator: 0).map { name in String(decoding: name, as: UTF8.self) }
    }

    package func setExtendedAttribute(_ name: String, to value: Data?, options: ExtendedAttributeOptions = []) throws(Errno) {
        let status: Int32 =
            switch value {
                case let value?:
                    unsafe value.withUnsafeBytes { buffer in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
                case nil: unsafe fremovexattr(rawValue, name, options.rawValue)
            }
        guard status == -1 else { return }
        let error = Errno(rawValue: errno)
        guard value == nil, error == .attributeNotFound else { throw error }
    }

    private static func sized(_ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        while true {
            let size: Int = unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0))
            guard size != -1 else { throw Errno(rawValue: errno) }
            guard size > 0 else { return Data() }
            var value = Data(count: size)
            let filled: Int = unsafe value.withUnsafeMutableBytes(read)
            switch (filled, Errno(rawValue: errno)) {
                case (0..., _): return filled == size ? value : value.prefix(filled)
                case (_, .outOfRange): continue
                case (_, let error): throw error
            }
        }
    }
}
